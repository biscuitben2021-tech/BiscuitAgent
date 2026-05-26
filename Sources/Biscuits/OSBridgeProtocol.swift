// OSBridgeProtocol.swift — Public contract for the OS backend.
// Both the legacy LinuxBridge and the new AgentOSBridge conform to this.
// Consumers (VMFilesApp, VMIDEApp, VMTerminalApp, BranchTracker, etc.)
// should depend on the protocol once Phase 3 migrates them.
// Location: Sources/Biscuits/v2/
//
// Declared as AnyObject so existing consumers that hold a
// `let bridge: LinuxBridge` (a class) can transition to
// `let bridge: any OSBridge` with minimal churn.

import Foundation

@MainActor
protocol OSBridge: AnyObject, ObservableObject {
    // Lifecycle
    var isReady: Bool { get }
    var isBooting: Bool { get }
    func ensureRunning() async throws

    // Shell
    func exec(_ command: String, timeout: Int) async -> (stdout: String, exitCode: Int)
    func interactiveExec(_ command: String, timeout: Int) async
        -> (stdout: String, exitCode: Int, workingDirectory: String, duration: TimeInterval)

    // Files
    func readFileRaw(_ path: String) async throws -> String
    func readFile(_ path: String) async throws -> String
    func writeFile(_ path: String, content: String) async throws
    func appendFile(_ path: String, content: String) async throws
    func deleteFile(_ path: String) async throws
    func moveFile(from: String, to: String) async throws
    func createDirectory(_ path: String) async throws
    func listDirectory(_ path: String?) async throws -> [LinuxFileNode]
    func exists(_ path: String) async -> Bool
    func search(query: String, path: String?, nameOnly: Bool)
        async throws -> [(path: String, preview: String)]
    func fileInfo(_ path: String) async throws -> LinuxFileInfo

    // Bulk
    func uploadFile(from localURL: URL, to path: String) async throws
    func downloadFile(from path: String) async throws -> URL
    func cleanupDownload(_ url: URL)

    // Tree + size
    var fileTree: LinuxFileNode? { get }
    func refreshFileTree(at path: String?, depth: Int) async
    func totalSize() async -> String
}
