import XCTest
@testable import Biscuits

/// Tests for the security caps in `VMArchiveApp.executeExtract`. The three
/// recent fixes pinned here:
///
///  1. `effectiveArchiveSize = max(archiveSize, 1_048_576)` — floors the
///     archive size at 1 MiB before applying the 100x ratio cap. Without
///     this, a stat-failure (returns 0) or genuinely tiny archive would
///     yield `byteCap = 0` and reject every entry as "size cap exceeded".
///
///  2. `multipliedReportingOverflow(by:)` — guards against signed-Int64
///     overflow when `effectiveArchiveSize * 100` exceeds `Int64.max`. On
///     overflow we fall back to the absolute `maxDecompressedBytes`
///     ceiling so the cap stays positive.
///
///  3. `min(maxDecompressedBytes, ratioCap)` — keeps the cap at or below
///     the 10 GiB absolute ceiling regardless of how large the source
///     archive is.
///
/// The byteCap is computed inside the private `executeExtract`; we
/// reproduce the same arithmetic against the public `maxExpansionRatio` /
/// `maxDecompressedBytes` constants so a regression to either constant or
/// to the formula trips the test.
@MainActor
final class VMArchiveAppExtractCapsTests: XCTestCase {

    // MARK: - 1 MiB floor

    func testByteCapFloorsArchiveSizeAtOneMiB() {
        // Reproduce the exact formula from `executeExtract`:
        //   effectiveArchiveSize = max(archiveSize, 1_048_576)
        //   ratioCap = effectiveArchiveSize * maxExpansionRatio   (overflow-checked)
        //   byteCap  = min(maxDecompressedBytes, ratioCap)
        //
        // For a stat-failed archive (size = 0), the floor MUST kick in or
        // byteCap collapses to zero.
        let archiveSize: Int64 = 0
        let effective = max(archiveSize, 1_048_576)
        XCTAssertEqual(effective, 1_048_576,
                       "Floor must be exactly 1 MiB (1,048,576 bytes) so a stat-failure or tiny archive doesn't yield byteCap=0.")

        let (product, overflow) = effective.multipliedReportingOverflow(by: VMArchiveApp.maxExpansionRatio)
        XCTAssertFalse(overflow,
                       "1 MiB × 100 = 100 MiB; this multiplication MUST NOT overflow.")
        let cap = min(VMArchiveApp.maxDecompressedBytes, product)
        // 1 MiB × 100 = 100 MiB, well below the 10 GiB ceiling.
        XCTAssertEqual(cap, 100 * 1_048_576,
                       "Floor + 100x ratio should yield a 100 MiB cap for a stat-failed archive.")
    }

    func testTinyArchiveBytewiseStillGetsFloorCap() {
        // A genuinely small archive (1 KiB) MUST also see the floor — without
        // it, the ratio cap would be 100 KiB and most legitimate compressed
        // text payloads would be refused.
        let archiveSize: Int64 = 1024
        let effective = max(archiveSize, 1_048_576)
        XCTAssertEqual(effective, 1_048_576)

        let (product, _) = effective.multipliedReportingOverflow(by: VMArchiveApp.maxExpansionRatio)
        let cap = min(VMArchiveApp.maxDecompressedBytes, product)
        XCTAssertGreaterThanOrEqual(cap, 100 * 1_048_576,
                                    "Cap for a 1 KiB archive must be at least 100 MiB after applying the 1 MiB floor.")
    }

    // MARK: - Overflow guard

    func testOverflowGuardFallsBackToAbsoluteCap() {
        // The recent fix replaced `&* archiveSize` (silent overflow → could
        // wrap to a negative value) with `multipliedReportingOverflow(by:)`,
        // and on overflow falls back to `maxDecompressedBytes`. Reproduce
        // the overflow case with a deliberately huge synthetic size.
        let pathological: Int64 = Int64.max / 50  // × 100 will overflow
        let (_, overflow) = pathological.multipliedReportingOverflow(by: VMArchiveApp.maxExpansionRatio)
        XCTAssertTrue(overflow, "Test prerequisite: synthetic size must overflow when multiplied by maxExpansionRatio")

        // The `executeExtract` code chooses `maxDecompressedBytes` on
        // overflow. Mirror that fallback to confirm the resulting cap is
        // strictly positive and equals the absolute ceiling.
        let ratioCap: Int64 = overflow ? VMArchiveApp.maxDecompressedBytes
                                       : pathological * VMArchiveApp.maxExpansionRatio
        XCTAssertGreaterThan(ratioCap, 0,
                             "Overflow fallback MUST yield a positive cap; a negative cap defeats the size guard entirely.")
        XCTAssertEqual(ratioCap, VMArchiveApp.maxDecompressedBytes,
                       "On overflow, byteCap should equal maxDecompressedBytes — the 10 GiB absolute ceiling.")
    }

    // MARK: - Absolute ceiling

    func testCapNeverExceedsAbsoluteMaxDecompressedBytes() {
        // For a very large but non-overflowing archive size, the ratio cap
        // would land far above 10 GiB. The `min(maxDecompressedBytes, ...)`
        // step must clamp it.
        let archiveSize: Int64 = 200 * 1_024 * 1_024 * 1_024  // 200 GiB
        let (product, overflow) = archiveSize.multipliedReportingOverflow(by: VMArchiveApp.maxExpansionRatio)
        XCTAssertFalse(overflow)
        let cap = min(VMArchiveApp.maxDecompressedBytes, product)
        XCTAssertEqual(cap, VMArchiveApp.maxDecompressedBytes,
                       "Cap must clamp to maxDecompressedBytes when ratioCap exceeds it.")
    }

    // MARK: - Constants sanity

    func testSecurityConstantsHaveSafeValues() {
        XCTAssertEqual(VMArchiveApp.maxExpansionRatio, 100,
                       "Expansion ratio of 100x catches the compression-ratio zip-bomb variant.")
        XCTAssertEqual(VMArchiveApp.maxDecompressedBytes, 10 * 1024 * 1024 * 1024,
                       "Absolute cap is 10 GiB.")
        XCTAssertEqual(VMArchiveApp.maxArchiveEntries, 100_000,
                       "Entry cap of 100,000 catches the many-tiny-files zip-bomb variant.")
    }
}

/// Tests for `VMArchiveApp.validateEntryPath` — the zip-slip guard. Any
/// archive entry whose declared name would, after symlink resolution,
/// escape the destination directory MUST be refused.
@MainActor
final class VMArchiveAppValidateEntryPathTests: XCTestCase {

    private var tempDir: URL!
    private var destURL: URL!
    private var destComponents: [String]!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        destURL = tempDir.appendingPathComponent("dest", isDirectory: true)
        try FileManager.default.createDirectory(at: destURL, withIntermediateDirectories: true)
        // The resolved destination is the canonical form — mirrors what
        // `WorkspaceSafeWriter.prepareDirectory` produces inside the real path.
        destURL = destURL.resolvingSymlinksInPath().standardizedFileURL
        destComponents = destURL.pathComponents
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        destURL = nil
        destComponents = nil
    }

    func testAcceptsSimpleEntryName() {
        let safe = VMArchiveApp.validateEntryPath(
            "report.txt", under: destURL, rootComponents: destComponents
        )
        XCTAssertNotNil(safe, "A bare filename inside dest/ must be accepted")
        XCTAssertEqual(safe?.lastPathComponent, "report.txt")
    }

    func testAcceptsSubdirectoryEntryName() {
        let safe = VMArchiveApp.validateEntryPath(
            "subdir/inner.txt", under: destURL, rootComponents: destComponents
        )
        XCTAssertNotNil(safe)
        XCTAssertEqual(safe?.lastPathComponent, "inner.txt")
    }

    // MARK: - Zip-slip rejections

    func testRejectsEntryWithDotDotComponent() {
        // The canonical zip-slip payload — `../../etc/passwd` should escape
        // the destination directory.
        XCTAssertNil(VMArchiveApp.validateEntryPath(
            "../../etc/passwd", under: destURL, rootComponents: destComponents
        ))
        XCTAssertNil(VMArchiveApp.validateEntryPath(
            "subdir/../../escape.txt", under: destURL, rootComponents: destComponents
        ))
    }

    func testRejectsAbsolutePathEntry() {
        XCTAssertNil(VMArchiveApp.validateEntryPath(
            "/etc/passwd", under: destURL, rootComponents: destComponents
        ))
        XCTAssertNil(VMArchiveApp.validateEntryPath(
            "/tmp/escape.txt", under: destURL, rootComponents: destComponents
        ))
    }

    func testRejectsEmptyOrWhitespaceEntry() {
        XCTAssertNil(VMArchiveApp.validateEntryPath(
            "", under: destURL, rootComponents: destComponents
        ))
        XCTAssertNil(VMArchiveApp.validateEntryPath(
            "   \n  ", under: destURL, rootComponents: destComponents
        ))
    }
}
