import XCTest
@testable import Biscuits

@MainActor
final class BranchTrackerPathSafetyTests: XCTestCase {

    func testSafeWorkspacePathAcceptsContainedFiles() {
        XCTAssertTrue(BranchTracker.isSafeWorkspacePath("/mnt/workspace/project/file.txt"))
        XCTAssertTrue(BranchTracker.isSafeWorkspacePath("/mnt/workspace/project/nested/file.swift"))
    }

    func testSafeWorkspacePathRejectsTraversalAndNonWorkspacePaths() {
        XCTAssertFalse(BranchTracker.isSafeWorkspacePath("/mnt/workspace/../.ssh/id_rsa"))
        XCTAssertFalse(BranchTracker.isSafeWorkspacePath("/mnt/workspace/project/../../escape.txt"))
        XCTAssertFalse(BranchTracker.isSafeWorkspacePath("/mnt/workspace/"))
        XCTAssertFalse(BranchTracker.isSafeWorkspacePath("/tmp/workspace/file.txt"))
    }
}
