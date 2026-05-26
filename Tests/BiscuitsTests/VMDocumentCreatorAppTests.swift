import PDFKit
import XCTest
@testable import Biscuits

@MainActor
final class VMDocumentCreatorAppTests: XCTestCase {
    private var tempDir: URL!
    private var workspace: WorkspaceHandle!
    private var vmState: VMState!
    private var app: VMDocumentCreatorApp!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        workspace = WorkspaceHandle._fromProvisionedRoot(tempDir)
        vmState = VMState()
        app = VMDocumentCreatorApp(vmState: vmState)
        app.workspace = workspace
    }

    override func tearDown() async throws {
        app = nil
        vmState = nil
        workspace = nil
        try? FileManager.default.removeItem(at: tempDir)
        try await super.tearDown()
    }

    func testDocumentCreatePDFWritesReadablePDFToDownloads() async throws {
        let result = await app.execute(ToolCall(
            name: "document_create_pdf",
            arguments: [
                "filename": .string("agent-made-report"),
                "title": .string("Agent Made Report"),
                "content": .string("""
                # Agent Made Report

                The agent can create a real PDF file.

                - Markdown input
                - Workspace-visible output
                """),
                "input_format": .string("markdown")
            ]
        ))

        XCTAssertFalse(result.isError, result.content)

        let pdfURL = workspace.downloadsURL.appendingPathComponent("agent-made-report.pdf")
        let data = try Data(contentsOf: pdfURL)
        XCTAssertTrue(data.starts(with: Data("%PDF".utf8)), "Expected PDF header at \(pdfURL.path)")

        let document = PDFDocument(url: pdfURL)
        XCTAssertNotNil(document, "PDFKit should open the generated PDF")
        XCTAssertGreaterThan(document?.pageCount ?? 0, 0)
    }

    /// PDFKit's text-extraction order follows the visual top-to-bottom
    /// layout. If the renderer accidentally flips the Y-axis (an earlier
    /// `scaleBy(1, -1)` + `translateBy(0, height)` did exactly that),
    /// PDF readers report extracted text last-line-first and the user
    /// sees the title at the bottom of the page in Preview. Pin the
    /// reading order so any future regression of that flip fails here.
    func testDocumentCreatePDFRendersTextInTopToBottomOrder() async throws {
        let result = await app.execute(ToolCall(
            name: "document_create_pdf",
            arguments: [
                "filename": .string("orientation-test"),
                "title": .string("FirstMarkerAlpha"),
                "content": .string("""
                Middle paragraph one.

                Middle paragraph two.

                LastMarkerOmega
                """),
                "input_format": .string("plain")
            ]
        ))
        XCTAssertFalse(result.isError, result.content)

        let pdfURL = workspace.downloadsURL.appendingPathComponent("orientation-test.pdf")
        let document = try XCTUnwrap(PDFDocument(url: pdfURL))
        let extracted = (0..<document.pageCount)
            .compactMap { document.page(at: $0)?.string }
            .joined(separator: "\n")

        guard let firstIdx = extracted.range(of: "FirstMarkerAlpha")?.lowerBound,
              let lastIdx  = extracted.range(of: "LastMarkerOmega")?.lowerBound else {
            XCTFail("Both markers must appear in the extracted text:\n\(extracted)")
            return
        }
        XCTAssertLessThan(firstIdx, lastIdx,
                          "Title (FirstMarkerAlpha) must extract before body's last line — extracted text was:\n\(extracted)")
    }

    func testRelevantToolDefinitionsIncludePDFCreatorForPDFIntent() {
        let store = BiscuitsSettingsStore(baseDirectory: tempDir)
        let router = AssistantToolRouter(settingsStore: store)
        router.register(app)

        let defs = router.relevantToolDefinitions(
            for: "Can you make me a PDF?",
            format: .anthropic
        )
        let names = Set(defs.compactMap { $0["name"] as? String })

        XCTAssertTrue(names.contains("document_create_pdf"),
                      "PDF creation intent should expose document_create_pdf, got: \(names)")
    }

    func testSettingsNormalizationEnablesDocumentAndPDFProviders() {
        var settings = BiscuitsSettings()
        settings.enabledAppIDs = ["files"]

        let normalized = settings.normalized()

        XCTAssertTrue(normalized.enabledAppIDs.contains("documents"))
        XCTAssertTrue(normalized.enabledAppIDs.contains("pdf"))
    }
}
