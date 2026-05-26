import XCTest
@testable import Biscuits

@MainActor
final class IDEGitIntegrationCommitGateTests: XCTestCase {
    private var tempDir: URL!
    private var previousAgentOSRoot: String?
    private var bridge: AgentOSBridge!
    private var tracker: BranchTracker!
    private var git: IDEGitIntegration!

    override func setUp() async throws {
        try await super.setUp()
        previousAgentOSRoot = UserDefaults.standard.string(
            forKey: AgentOSPaths.rootPathDefaultsKey
        )
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        AgentOSPaths.setRoot(tempDir)
        bridge = AgentOSBridge()
        tracker = BranchTracker(bridge: bridge)
        git = IDEGitIntegration(bridge: bridge)
        git.branchTracker = tracker
    }

    override func tearDown() async throws {
        git = nil
        tracker = nil
        bridge = nil
        if let previousAgentOSRoot {
            UserDefaults.standard.set(previousAgentOSRoot, forKey: AgentOSPaths.rootPathDefaultsKey)
        } else {
            AgentOSPaths.clearRoot()
        }
        previousAgentOSRoot = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        try await super.tearDown()
    }

    func testCommitPausesWhenBranchTrackerHasPendingReview() async {
        _ = await tracker.branchForWrite("/mnt/workspace/Project/File.swift", contentBefore: "old")
        XCTAssertEqual(tracker.pendingCount, 1)

        let result = await git.commit(message: "agent edits")

        XCTAssertTrue(result.contains("Commit paused"))
        XCTAssertTrue(result.contains("1 staged agent file change"))
    }
}
