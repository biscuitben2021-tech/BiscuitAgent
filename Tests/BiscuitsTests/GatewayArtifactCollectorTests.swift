import XCTest
@testable import Biscuits

final class GatewayArtifactCollectorTests: XCTestCase {

    // MARK: - extractWorkspacePaths

    func testExtractsSingleWorkspacePath() {
        let content = "Image saved to /root/Workspace/Downloads/foo.png (200KB)"
        let paths = GatewayArtifactCollector.extractWorkspacePaths(from: content)
        XCTAssertEqual(paths, ["/root/Workspace/Downloads/foo.png"])
    }

    func testExtractsMultipleWorkspacePaths() {
        let content = """
        Saved /root/Workspace/Downloads/a.png and /root/Workspace/Downloads/b.png
        """
        let paths = GatewayArtifactCollector.extractWorkspacePaths(from: content)
        XCTAssertEqual(paths, [
            "/root/Workspace/Downloads/a.png",
            "/root/Workspace/Downloads/b.png"
        ])
    }

    func testStopsAtPunctuation() {
        let content = "Wrote to '/root/Workspace/Downloads/foo.png', then quit."
        let paths = GatewayArtifactCollector.extractWorkspacePaths(from: content)
        XCTAssertEqual(paths, ["/root/Workspace/Downloads/foo.png"])
    }

    func testDeduplicatesSamePath() {
        let content = "/root/Workspace/a.txt /root/Workspace/a.txt /root/Workspace/a.txt"
        let paths = GatewayArtifactCollector.extractWorkspacePaths(from: content)
        XCTAssertEqual(paths, ["/root/Workspace/a.txt"])
    }

    func testRejectsTrailingSlashAndPrefixOnly() {
        let content = "Got /root/Workspace/ and /root/Workspace/dir/"
        let paths = GatewayArtifactCollector.extractWorkspacePaths(from: content)
        XCTAssertTrue(paths.isEmpty)
    }

    func testReturnsEmptyWhenNoWorkspacePrefix() {
        let paths = GatewayArtifactCollector.extractWorkspacePaths(from: "no paths here")
        XCTAssertTrue(paths.isEmpty)
    }

    // MARK: - collect()

    func testCollectsArtifactFromFilesWritePathArgument() {
        let call = ToolCall(
            id: "call-1",
            name: "files_write",
            arguments: ["path": .string("/root/Workspace/Downloads/note.txt")]
        )
        let assistant = AssistantMessage(role: .assistant, text: "", toolCalls: [call])
        let result = AssistantMessage(
            role: .tool,
            text: "",
            toolResult: ToolResultPayload(toolCallID: "call-1", content: "ok", isError: false)
        )
        let artifacts = GatewayArtifactCollector.collect(from: [assistant, result])
        XCTAssertEqual(artifacts.count, 1)
        XCTAssertEqual(artifacts.first?.agentPath, "/root/Workspace/Downloads/note.txt")
        XCTAssertEqual(artifacts.first?.displayName, "note.txt")
        XCTAssertEqual(artifacts.first?.toolName, "files_write")
        XCTAssertEqual(artifacts.first?.kind, .document)
    }

    func testCollectsArtifactFromImageGenerateResultContent() {
        let call = ToolCall(id: "img-1", name: "image_generate", arguments: [:])
        let assistant = AssistantMessage(role: .assistant, text: "", toolCalls: [call])
        let result = AssistantMessage(
            role: .tool,
            text: "",
            toolResult: ToolResultPayload(
                toolCallID: "img-1",
                content: "Image saved to /root/Workspace/Downloads/diagram.png (45KB)",
                isError: false
            )
        )
        let artifacts = GatewayArtifactCollector.collect(from: [assistant, result])
        XCTAssertEqual(artifacts.count, 1)
        XCTAssertEqual(artifacts.first?.agentPath, "/root/Workspace/Downloads/diagram.png")
        XCTAssertEqual(artifacts.first?.kind, .image)
    }

    func testSkipsErroredToolResults() {
        let call = ToolCall(
            id: "call-2",
            name: "files_write",
            arguments: ["path": .string("/root/Workspace/Downloads/x.txt")]
        )
        let assistant = AssistantMessage(role: .assistant, text: "", toolCalls: [call])
        let result = AssistantMessage(
            role: .tool,
            text: "",
            toolResult: ToolResultPayload(toolCallID: "call-2", content: "disk full", isError: true)
        )
        XCTAssertTrue(GatewayArtifactCollector.collect(from: [assistant, result]).isEmpty)
    }

    func testRejectsPathTraversalSegments() {
        let call = ToolCall(
            id: "evil",
            name: "files_write",
            arguments: ["path": .string("/root/Workspace/../../etc/passwd")]
        )
        let assistant = AssistantMessage(role: .assistant, text: "", toolCalls: [call])
        let result = AssistantMessage(
            role: .tool,
            text: "",
            toolResult: ToolResultPayload(toolCallID: "evil", content: "ok", isError: false)
        )
        XCTAssertTrue(GatewayArtifactCollector.collect(from: [assistant, result]).isEmpty)
    }

    func testRespectsPerTurnCap() {
        // 12 image_generate calls all reporting paths — the collector caps at
        // maxArtifactsPerTurn (8 at time of writing). Use the public constant.
        let cap = GatewayArtifactCollector.maxArtifactsPerTurn
        var msgs: [AssistantMessage] = []
        for i in 0..<(cap + 4) {
            let call = ToolCall(id: "c\(i)", name: "image_generate", arguments: [:])
            msgs.append(AssistantMessage(role: .assistant, text: "", toolCalls: [call]))
            msgs.append(AssistantMessage(
                role: .tool,
                text: "",
                toolResult: ToolResultPayload(
                    toolCallID: "c\(i)",
                    content: "Image saved to /root/Workspace/Downloads/file\(i).png (1KB)",
                    isError: false
                )
            ))
        }
        let artifacts = GatewayArtifactCollector.collect(from: msgs)
        XCTAssertEqual(artifacts.count, cap)
    }

    func testTrimsWhitespaceFromArgumentPath() {
        let call = ToolCall(
            id: "call-3",
            name: "files_write",
            arguments: ["path": .string("   /root/Workspace/Downloads/n.txt  ")]
        )
        let assistant = AssistantMessage(role: .assistant, text: "", toolCalls: [call])
        let result = AssistantMessage(
            role: .tool,
            text: "",
            toolResult: ToolResultPayload(toolCallID: "call-3", content: "ok", isError: false)
        )
        let artifacts = GatewayArtifactCollector.collect(from: [assistant, result])
        XCTAssertEqual(artifacts.first?.agentPath, "/root/Workspace/Downloads/n.txt")
    }

    func testIgnoresEmptyOrWhitespaceArgumentPath() {
        let call = ToolCall(
            id: "call-4",
            name: "files_write",
            arguments: ["path": .string("   ")]
        )
        let assistant = AssistantMessage(role: .assistant, text: "", toolCalls: [call])
        let result = AssistantMessage(
            role: .tool,
            text: "",
            toolResult: ToolResultPayload(toolCallID: "call-4", content: "ok", isError: false)
        )
        XCTAssertTrue(GatewayArtifactCollector.collect(from: [assistant, result]).isEmpty)
    }
}
