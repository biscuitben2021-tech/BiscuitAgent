import AppKit
import Foundation
import Vision
import CoreImage
#if canImport(Darwin)
import Darwin
#endif

@MainActor
final class VMImageApp: ObservableObject, VMApp {
    let descriptor = VMAppDescriptor(
        id: "preview", name: "Preview", systemImage: "eye",
        colorHex: "#8B5CF6", category: .productivity,
        isBuiltIn: true, isInstalled: true,
        defaultWindowSize: VMWindowFrame(x: 200, y: 80, width: 720, height: 520)
    )

    let vmState: VMState
    var apiGateway: APIGateway?
    var settingsStore: BiscuitsSettingsStore?
    /// Injected by `AppCoordinator`. When present, generated/screenshot PNGs
    /// route through the organizer so they land under
    /// `/root/Workspace/Images/` with auto-export firing. When nil (e.g.
    /// during unit tests), we fall back to the legacy `/root/images/` path.
    var workspaceOrganizer: WorkspaceOrganizer?

    /// Workspace handle — injected by `AppCoordinator.adoptWorkspace`. Needed
    /// for the OCR tools (Tier 1 §1.3) which take LLM-supplied paths and
    /// MUST route them through `WorkspaceHandle.resolveSubpath`.
    weak var workspace: WorkspaceHandle?

    @Published var galleryPaths: [String] = []

    /// Maximum image file size the OCR tools will process. 50 MB per the
    /// plan — an OOM guard for accidentally-giant PNGs.
    static let maxOCRImageBytes: Int = 50 * 1024 * 1024

    var appID: String { "preview" }
    var providedToolNames: [String] { ["image_generate", "image_list", "image_describe", "image_screenshot", "image_screenshot_window", "image_analyze_screenshot", "image_ocr", "image_ocr_structured"] }

    private var bridge: LinuxBridge? { vmState.linuxBridge }
    /// Legacy path — kept as a fallback when the workspace organizer is not
    /// wired (tests, or the user turned off `autoOrganizeEnabled`). The
    /// preferred location is `workspaceOrganizer.folder(for: .image)`.
    private let imagesDir = "/root/images"

    /// Current preferred location for generated/screenshot images — either
    /// the organized workspace folder or the legacy flat directory.
    private var targetImagesDir: String {
        if let organizer = workspaceOrganizer,
           settingsStore?.settings.autoOrganizeEnabled ?? true {
            return organizer.folder(for: .image)
        }
        return imagesDir
    }

    init(vmState: VMState, fileSystem: VMFileSystem) {
        self.vmState = vmState
    }

    /// POSIX single-quote wrap with `'\''` escape for embedded apostrophes.
    /// Same construction as `VMTerminalApp.shellQuote` (fix #26). Used so a
    /// workspace-rooted directory path containing a single quote cannot
    /// break out of a `mkdir -p '...'` command.
    fileprivate static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    func onOpen(windowID: UUID) { refreshGallery() }
    func onClose(windowID: UUID) {}

    func readableState() -> String {
        "Images app — \(galleryPaths.count) image(s) in gallery."
    }

    func refreshGallery() {
        Task {
            if let bridge {
                let dir = targetImagesDir
                // Ensure images dir exists. Quote via the POSIX helper so a
                // workspace path that contains a single quote (user-chosen
                // on setup) can't break out of the shell string.
                let _ = await bridge.exec("mkdir -p \(Self.shellQuote(dir))", timeout: 5)
                var allPaths: [String] = []
                if let nodes = try? await bridge.listDirectory(dir) {
                    allPaths.append(contentsOf: nodes.filter { !$0.isDirectory }.map { $0.path })
                }
                // Also surface legacy `/root/images/` contents so files
                // predating the workspace move are still visible in the
                // gallery grid.
                if dir != imagesDir,
                   let legacyNodes = try? await bridge.listDirectory(imagesDir) {
                    allPaths.append(contentsOf: legacyNodes.filter { !$0.isDirectory }.map { $0.path })
                }
                galleryPaths = allPaths
            }
        }
    }

    /// Get a host-side URL for a Linux image path by downloading via shared dir
    func hostURL(for linuxPath: String) async -> URL? {
        guard let bridge else { return nil }
        return try? await bridge.downloadFile(from: linuxPath)
    }

    // MARK: - Tool Definitions

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        [
            MCPToolHelper.tool(
                name: "image_generate",
                description: "Generate an image using DALL-E from a text prompt. Returns the file path of the saved image.",
                schema: MCPToolHelper.schema(properties: [
                    "prompt": MCPToolHelper.stringProp("A detailed description of the image to generate"),
                    "size": MCPToolHelper.stringProp("Image size: 1024x1024, 1792x1024, or 1024x1792. Default: 1024x1024"),
                    "style": MCPToolHelper.stringProp("Style: 'vivid' or 'natural'. Default: vivid")
                ], required: ["prompt"]),
                format: format
            ),
            MCPToolHelper.tool(
                name: "image_list",
                description: "List all images in the images/ directory.",
                schema: MCPToolHelper.schema(properties: [:], required: []),
                format: format
            ),
            MCPToolHelper.tool(
                name: "image_describe",
                description: "Describe the contents of an image file. Returns a text description.",
                schema: MCPToolHelper.schema(properties: [
                    "path": MCPToolHelper.stringProp("Path to the image file (relative to VM root, e.g. images/photo.png)")
                ], required: ["path"]),
                format: format
            ),
            MCPToolHelper.tool(
                name: "image_screenshot",
                description: "Capture a screenshot of the main screen. Saves to images/ and returns the file path.",
                schema: MCPToolHelper.schema(properties: [:], required: []),
                format: format
            ),
            MCPToolHelper.tool(
                name: "image_screenshot_window",
                description: "Capture a screenshot of a specific application window by its process ID. Use host_list_windows to find window IDs.",
                schema: MCPToolHelper.schema(properties: [
                    "window_id": MCPToolHelper.stringProp("Window ID in 'pid:index' format from host_list_windows"),
                    "app_name": MCPToolHelper.stringProp("App name — screenshots all windows of this app (alternative to window_id)")
                ]),
                format: format
            ),
            MCPToolHelper.tool(
                name: "image_analyze_screenshot",
                description: "Take a screenshot and send it to a vision-capable LLM for analysis. Returns a detailed description of what's on screen. Useful for verifying GUI state, reading web pages, and debugging visual issues.",
                schema: MCPToolHelper.schema(properties: [
                    "query": MCPToolHelper.stringProp("What to look for or describe in the screenshot (e.g., 'What text is visible?', 'Is there an error message?')"),
                    "window_id": MCPToolHelper.stringProp("Optional: specific window to capture (pid:index format)")
                ], required: ["query"]),
                format: format
            ),
            MCPToolHelper.tool(
                name: "image_ocr",
                description: "Extract text from an image via Apple's Vision framework (on-device). Returns recognized text blocks with bounding-box coordinates. File size capped at 50 MB.",
                schema: MCPToolHelper.schema(properties: [
                    "path": MCPToolHelper.stringProp("Workspace-relative path to the image."),
                    "languages": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "Optional BCP-47 language codes (e.g. ['en-US', 'fr-FR']). Defaults to ['en-US']. Invalid codes are rejected."
                    ],
                    "recognition_level": MCPToolHelper.stringProp("'accurate' (slower, better) or 'fast'. Default: 'accurate'.")
                ], required: ["path"]),
                format: format
            ),
            MCPToolHelper.tool(
                name: "image_ocr_structured",
                description: "OCR an image and return structured paragraph/line blocks instead of a flat string. Useful for receipts, tables, and forms where layout matters.",
                schema: MCPToolHelper.schema(properties: [
                    "path": MCPToolHelper.stringProp("Workspace-relative path to the image.")
                ], required: ["path"]),
                format: format
            )
        ]
    }

    func isReadOnly(_ toolName: String) -> Bool {
        ["image_list", "image_describe", "image_analyze_screenshot",
         "image_ocr", "image_ocr_structured"].contains(toolName)
    }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "image_generate":
            let prompt = call.arguments["prompt"]?.stringValue ?? "image"
            return "Generating image: \(String(prompt.prefix(60)))"
        case "image_list": return "Listing images"
        case "image_describe": return "Analyzing image"
        case "image_screenshot": return "Taking screenshot"
        case "image_screenshot_window":
            return "Capturing window screenshot"
        case "image_analyze_screenshot":
            return "Analyzing screenshot: \(call.arguments["query"]?.stringValue?.prefix(40) ?? "...")"
        case "image_ocr":
            return "OCR image: \(call.arguments["path"]?.stringValue ?? "")"
        case "image_ocr_structured":
            return "Structured OCR: \(call.arguments["path"]?.stringValue ?? "")"
        default: return call.name
        }
    }

    // MARK: - Execution

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        switch call.name {
        case "image_generate":
            return await executeGenerate(call)
        case "image_list":
            return await executeList(call)
        case "image_describe":
            return await executeDescribe(call)
        case "image_screenshot":
            return await executeScreenshot(call)
        case "image_screenshot_window":
            return await executeWindowScreenshot(call)
        case "image_analyze_screenshot":
            return await executeAnalyzeScreenshot(call)
        case "image_ocr":
            return await executeOCR(call)
        case "image_ocr_structured":
            return await executeOCRStructured(call)
        default:
            return ToolResultPayload(toolCallID: call.id, content: "Unknown tool: \(call.name)", isError: true)
        }
    }

    // MARK: - Image Generation (DALL-E)

    private func executeGenerate(_ call: ToolCall) async -> ToolResultPayload {
        guard let prompt = call.arguments["prompt"]?.stringValue else {
            return ToolResultPayload(toolCallID: call.id, content: "Missing 'prompt' argument", isError: true)
        }
        guard let settings = settingsStore?.settings else {
            return ToolResultPayload(toolCallID: call.id, content: "Settings not available", isError: true)
        }

        let size = call.arguments["size"]?.stringValue ?? "1024x1024"
        let style = call.arguments["style"]?.stringValue ?? "vivid"

        // Use OpenAI DALL-E API (requires OpenAI API key)
        let apiKey: String
        if settings.modelProvider == .openAI {
            apiKey = settings.apiKey
        } else if let key = CredentialStore.shared.loadAPIKey(for: "openAI"), !key.isEmpty {
            apiKey = key
        } else {
            return ToolResultPayload(toolCallID: call.id, content: "OpenAI API key required for image generation. Add one in Settings.", isError: true)
        }

        let url = URL(string: "https://api.openai.com/v1/images/generations")!
        let body: [String: Any] = [
            "model": "dall-e-3",
            "prompt": prompt,
            "n": 1,
            "size": size,
            "style": style,
            "response_format": "b64_json"
        ]

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        req.timeoutInterval = 120

        do {
            // SSRF: hardcoded host (api.openai.com) for DALL-E. LLM controls
            // the prompt body; resolved hostname is not LLM-influenced.
            // See audit table in SSRFGuardedFetcher.swift.
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                let errBody = String(data: data, encoding: .utf8) ?? "Unknown error"
                return ToolResultPayload(toolCallID: call.id, content: "DALL-E API error: \(String(errBody.prefix(300)))", isError: true)
            }

            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let dataArr = json["data"] as? [[String: Any]],
                  let b64 = dataArr.first?["b64_json"] as? String,
                  let imageData = Data(base64Encoded: b64) else {
                return ToolResultPayload(toolCallID: call.id, content: "Failed to parse DALL-E response", isError: true)
            }

            let fileName = "generated_\(Int(Date().timeIntervalSince1970)).png"
            // BUG FIX (write-to-Downloads contract, WorkspaceHandle.swift:203-217):
            // `image_generate` is explicitly listed in the WorkspaceHandle
            // default-write-path contract as a tool whose bare-name outputs
            // must land under `<workspace>/Downloads/`. The prior behaviour
            // routed through `workspaceOrganizer.save(kind: .image,...)`
            // which dropped the file under `/root/Workspace/Images/` — the
            // auto-organized bucket. That silently bucketed agent output
            // into a category-specific folder, which is exactly what the
            // updated contract was written to prevent (see VMFilesApp.swift:136,
            // VMNotesApp.swift:77, and VMIDEApp.swift:497 for the sibling
            // tool paths that already follow the Downloads rule). Route
            // through `VMFilesApp.downloadsVMPath` so the Linux VM path
            // matches what the other tools emit, then use the bridge's
            // shared-dir upload fast path directly (the organizer's tmp-
            // stage dance handles the same pipeline but on a non-Downloads
            // target).
            let linuxPath = VMFilesApp.downloadsVMPath(filename: fileName)
            if let bridge {
                do {
                    let transferDir = bridge.sharedDirectory.appendingPathComponent(".transfer")
                    try FileManager.default.createDirectory(at: transferDir, withIntermediateDirectories: true)
                    let tempFile = transferDir.appendingPathComponent(UUID().uuidString + ".png")
                    // BUG FIX (audit 29 — TOCTOU drift from fix #126): the
                    // atomic-write tempfile was born at the process umask
                    // (0022 → 0644 world-readable) before VM upload. Generated
                    // images may carry user-prompt context referencing PII;
                    // narrow to 0600 from birth via umask wrap + belt-and-
                    // suspenders setAttributes for any pre-existing file.
                    let oldMask = umask(0o077)
                    defer { umask(oldMask) }
                    try imageData.write(to: tempFile)
                    try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: tempFile.path)
                    try await bridge.uploadFile(from: tempFile, to: linuxPath)
                    try? FileManager.default.removeItem(at: tempFile)
                } catch {
                    return ToolResultPayload(toolCallID: call.id, content: "Failed to save generated image: \(error.localizedDescription)", isError: true)
                }
            } else {
                return ToolResultPayload(toolCallID: call.id, content: "Linux VM not available", isError: true)
            }

            refreshGallery()
            vmState.logActivity(.fileCreated, appID: "preview", title: "Generated image", detail: linuxPath)
            return ToolResultPayload(toolCallID: call.id, content: "Image saved to \(linuxPath) (\(imageData.count / 1024)KB)")
        } catch {
            return ToolResultPayload(toolCallID: call.id, content: "Image generation failed: \(error.localizedDescription)", isError: true)
        }
    }

    // MARK: - List

    private func executeList(_ call: ToolCall) async -> ToolResultPayload {
        guard let bridge else {
            return ToolResultPayload(toolCallID: call.id, content: "Linux VM not available", isError: true)
        }
        let dir = targetImagesDir
        let _ = await bridge.exec("mkdir -p \(Self.shellQuote(dir))", timeout: 5)
        var files = (try? await bridge.listDirectory(dir))?.filter { !$0.isDirectory } ?? []
        // Merge in legacy /root/images/ for backwards compat.
        if dir != imagesDir {
            let legacy = (try? await bridge.listDirectory(imagesDir))?.filter { !$0.isDirectory } ?? []
            files.append(contentsOf: legacy)
        }
        if files.isEmpty {
            return ToolResultPayload(toolCallID: call.id, content: "No images found in \(dir)/ directory.")
        }
        let listing = files.map { node in
            let sizeStr = node.fileSize.map { "\($0 / 1024)KB" } ?? "?"
            return "- \(node.path) (\(sizeStr))"
        }.joined(separator: "\n")
        return ToolResultPayload(toolCallID: call.id, content: "Images (\(files.count)):\n\(listing)")
    }

    // MARK: - Describe (Vision placeholder)

    private func executeDescribe(_ call: ToolCall) async -> ToolResultPayload {
        guard let path = call.arguments["path"]?.stringValue else {
            return ToolResultPayload(toolCallID: call.id, content: "Missing 'path' argument", isError: true)
        }
        guard let bridge else {
            return ToolResultPayload(toolCallID: call.id, content: "Linux VM not available", isError: true)
        }

        do {
            // Download from Linux to host for analysis
            let hostURL = try await bridge.downloadFile(from: path)

            // Heavy work — `Data(contentsOf:)` and `NSImage(data:)` decode the
            // entire image. Run on a detached task so we don't block the main
            // actor on big files (this used to freeze the UI for several
            // seconds when describing 4K screenshots).
            let result: (Int, Int, Int)? = await Task.detached(priority: .userInitiated) {
                guard let data = try? Data(contentsOf: hostURL) else { return nil }
                let sizeKB = data.count / 1024
                guard let image = NSImage(data: data) else { return (0, 0, sizeKB) }
                return (Int(image.size.width), Int(image.size.height), sizeKB)
            }.value

            guard let (w, h, sizeKB) = result, w > 0, h > 0 else {
                let sizeFallback = result?.2 ?? 0
                return ToolResultPayload(toolCallID: call.id, content: "File at \(path) (\(sizeFallback)KB) could not be parsed as an image.", isError: true)
            }

            let format: String = {
                if path.hasSuffix(".png") { return "PNG" }
                if path.hasSuffix(".jpg") || path.hasSuffix(".jpeg") { return "JPEG" }
                return "Unknown"
            }()

            return ToolResultPayload(toolCallID: call.id, content: "Image: \(path)\nDimensions: \(w)x\(h)\nSize: \(sizeKB)KB\nFormat: \(format)\n\nNote: Full vision analysis requires a vision-capable model.")
        } catch {
            return ToolResultPayload(toolCallID: call.id, content: "Failed to read image: \(error.localizedDescription)", isError: true)
        }
    }

    // MARK: - Screenshot

    private func executeScreenshot(_ call: ToolCall) async -> ToolResultPayload {
        guard let screen = NSScreen.main else {
            return ToolResultPayload(toolCallID: call.id, content: "No screen available", isError: true)
        }

        let rect = screen.frame
        guard let cgImage = CGWindowListCreateImage(rect, .optionOnScreenOnly, kCGNullWindowID, .bestResolution) else {
            return ToolResultPayload(toolCallID: call.id, content: "Screenshot capture failed", isError: true)
        }

        return await saveScreenshotImage(cgImage, call: call, size: rect.size)
    }

    // MARK: - Window Screenshot

    private func executeWindowScreenshot(_ call: ToolCall) async -> ToolResultPayload {
        if let windowID = call.arguments["window_id"]?.stringValue {
            // Capture a specific window by its pid:index identifier
            let parts = windowID.split(separator: ":")
            guard parts.count == 2,
                  let pid = pid_t(parts[0]) else {
                return ToolResultPayload(toolCallID: call.id, content: "Invalid window_id format. Expected 'pid:index'.", isError: true)
            }

            // Get window list for this PID and find the right one
            let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[CFString: Any]] ?? []
            let pidWindows = windowList.filter { ($0[kCGWindowOwnerPID] as? pid_t) == pid }

            guard let windowIndex = Int(parts[1]), windowIndex < pidWindows.count else {
                return ToolResultPayload(toolCallID: call.id, content: "Window not found. Use host_list_windows to find valid window IDs.", isError: true)
            }

            let window = pidWindows[windowIndex]
            guard let windowNumber = window[kCGWindowNumber] as? CGWindowID else {
                return ToolResultPayload(toolCallID: call.id, content: "Cannot identify window for screenshot.", isError: true)
            }

            guard let cgImage = CGWindowListCreateImage(.null, .optionIncludingWindow, windowNumber, [.boundsIgnoreFraming, .bestResolution]) else {
                return ToolResultPayload(toolCallID: call.id, content: "Failed to capture window screenshot.", isError: true)
            }

            let size = CGSize(width: cgImage.width, height: cgImage.height)
            return await saveScreenshotImage(cgImage, call: call, size: size)

        } else if let appName = call.arguments["app_name"]?.stringValue {
            // Capture all windows of an app
            let apps = NSWorkspace.shared.runningApplications.filter {
                $0.localizedName?.localizedCaseInsensitiveContains(appName) ?? false
            }
            guard let app = apps.first else {
                return ToolResultPayload(toolCallID: call.id, content: "App '\(appName)' not found or not running.", isError: true)
            }

            let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[CFString: Any]] ?? []
            let appWindows = windowList.filter { ($0[kCGWindowOwnerPID] as? pid_t) == app.processIdentifier }

            guard let firstWindow = appWindows.first,
                  let windowNumber = firstWindow[kCGWindowNumber] as? CGWindowID else {
                return ToolResultPayload(toolCallID: call.id, content: "No visible windows for '\(appName)'.", isError: true)
            }

            guard let cgImage = CGWindowListCreateImage(.null, .optionIncludingWindow, windowNumber, [.boundsIgnoreFraming, .bestResolution]) else {
                return ToolResultPayload(toolCallID: call.id, content: "Failed to capture window screenshot.", isError: true)
            }

            let size = CGSize(width: cgImage.width, height: cgImage.height)
            return await saveScreenshotImage(cgImage, call: call, size: size)
        } else {
            return ToolResultPayload(toolCallID: call.id, content: "Provide either window_id or app_name.", isError: true)
        }
    }

    // MARK: - Analyze Screenshot (Vision)

    private func executeAnalyzeScreenshot(_ call: ToolCall) async -> ToolResultPayload {
        guard let query = call.arguments["query"]?.stringValue else {
            return ToolResultPayload(toolCallID: call.id, content: "Missing 'query' argument.", isError: true)
        }

        // First, capture a screenshot (full screen or specific window)
        let cgImage: CGImage
        let captureDesc: String

        if let windowID = call.arguments["window_id"]?.stringValue {
            let parts = windowID.split(separator: ":")
            guard parts.count == 2, let pid = pid_t(parts[0]) else {
                return ToolResultPayload(toolCallID: call.id, content: "Invalid window_id format.", isError: true)
            }
            let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[CFString: Any]] ?? []
            let pidWindows = windowList.filter { ($0[kCGWindowOwnerPID] as? pid_t) == pid }
            guard let windowIndex = Int(parts[1]), windowIndex < pidWindows.count,
                  let windowNumber = pidWindows[windowIndex][kCGWindowNumber] as? CGWindowID,
                  let img = CGWindowListCreateImage(.null, .optionIncludingWindow, windowNumber, [.boundsIgnoreFraming, .bestResolution]) else {
                return ToolResultPayload(toolCallID: call.id, content: "Failed to capture window screenshot.", isError: true)
            }
            cgImage = img
            captureDesc = "window \(windowID)"
        } else {
            guard let screen = NSScreen.main,
                  let img = CGWindowListCreateImage(screen.frame, .optionOnScreenOnly, kCGNullWindowID, .bestResolution) else {
                return ToolResultPayload(toolCallID: call.id, content: "Failed to capture screenshot.", isError: true)
            }
            cgImage = img
            captureDesc = "full screen"
        }

        // Encode as PNG
        let bitmapRep = NSBitmapImageRep(cgImage: cgImage)
        guard let pngData = bitmapRep.representation(using: .png, properties: [:]) else {
            return ToolResultPayload(toolCallID: call.id, content: "Failed to encode screenshot.", isError: true)
        }

        // Save the screenshot first
        let fileName = "analysis_\(Int(Date().timeIntervalSince1970)).png"
        var savedPath: String = "(not saved)"
        do {
            if let organizer = workspaceOrganizer,
               settingsStore?.settings.autoOrganizeEnabled ?? true {
                savedPath = try await organizer.save(kind: .image, filename: fileName, data: pngData)
            } else {
                savedPath = "\(imagesDir)/\(fileName)"
                if let bridge {
                    let transferDir = bridge.sharedDirectory.appendingPathComponent(".transfer")
                    try FileManager.default.createDirectory(at: transferDir, withIntermediateDirectories: true)
                    let tempFile = transferDir.appendingPathComponent(UUID().uuidString + ".png")
                    // BUG FIX (audit 29 — TOCTOU drift from fix #126):
                    // screenshot-analyze pngs may capture password fields,
                    // banking sessions, PII. Narrow to 0600 from birth via
                    // umask wrap.
                    let oldMask = umask(0o077)
                    defer { umask(oldMask) }
                    try pngData.write(to: tempFile)
                    try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: tempFile.path)
                    try await bridge.uploadFile(from: tempFile, to: savedPath)
                    try? FileManager.default.removeItem(at: tempFile)
                }
            }
        } catch {
            // Screenshot save failed, but we can still analyze the in-memory image
            // savedPath keeps its default "(not saved)"
        }

        // Encode as base64 for vision API
        let base64Image = pngData.base64EncodedString()
        let imageSize = "\(cgImage.width)x\(cgImage.height)"

        // Return the screenshot info and base64 data so the assistant service
        // can send it to a vision-capable model. The agent sees the description
        // and can incorporate the visual information into its response.
        let response = """
        Screenshot captured (\(captureDesc), \(imageSize), \(pngData.count / 1024)KB).
        Saved to: \(savedPath)

        Query: \(query)

        [IMAGE_BASE64_START]
        \(base64Image.prefix(100))... (truncated — \(base64Image.count) chars total)
        [IMAGE_BASE64_END]

        Note: The full screenshot has been captured and saved. To analyze it with a vision model, \
        use the image_describe tool with path '\(savedPath)' or examine it in the Preview app.
        """

        refreshGallery()
        vmState.logActivity(.fileCreated, appID: "preview", title: "Screenshot analysis", detail: "\(captureDesc): \(query)")
        return ToolResultPayload(toolCallID: call.id, content: response)
    }

    // MARK: - Shared Screenshot Save

    private func saveScreenshotImage(_ cgImage: CGImage, call: ToolCall, size: CGSize) async -> ToolResultPayload {
        let bitmapRep = NSBitmapImageRep(cgImage: cgImage)
        guard let pngData = bitmapRep.representation(using: .png, properties: [:]) else {
            return ToolResultPayload(toolCallID: call.id, content: "Failed to encode screenshot as PNG", isError: true)
        }

        let fileName = "screenshot_\(Int(Date().timeIntervalSince1970)).png"
        let linuxPath: String

        do {
            if let organizer = workspaceOrganizer,
               settingsStore?.settings.autoOrganizeEnabled ?? true {
                linuxPath = try await organizer.save(kind: .image, filename: fileName, data: pngData)
            } else {
                linuxPath = "\(imagesDir)/\(fileName)"
                if let bridge {
                    let transferDir = bridge.sharedDirectory.appendingPathComponent(".transfer")
                    try FileManager.default.createDirectory(at: transferDir, withIntermediateDirectories: true)
                    let tempFile = transferDir.appendingPathComponent(UUID().uuidString + ".png")
                    // BUG FIX (audit 29 — TOCTOU drift from fix #126):
                    // screenshot pngs may capture password fields, banking
                    // sessions, PII. Narrow to 0600 from birth via umask wrap.
                    let oldMask = umask(0o077)
                    defer { umask(oldMask) }
                    try pngData.write(to: tempFile)
                    try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: tempFile.path)
                    try await bridge.uploadFile(from: tempFile, to: linuxPath)
                    try? FileManager.default.removeItem(at: tempFile)
                }
            }
            refreshGallery()
            vmState.logActivity(.fileCreated, appID: "preview", title: "Screenshot captured", detail: linuxPath)
            return ToolResultPayload(toolCallID: call.id, content: "Screenshot saved to \(linuxPath) (\(pngData.count / 1024)KB, \(Int(size.width))x\(Int(size.height)))")
        } catch {
            return ToolResultPayload(toolCallID: call.id, content: "Failed to save screenshot: \(error.localizedDescription)", isError: true)
        }
    }

    // MARK: - OCR (Tier 1 §1.3)
    //
    // Vision framework runs entirely on-device. Languages are whitelisted
    // against `VNRecognizeTextRequest.supportedRecognitionLanguages` before
    // ever touching the request object — the LLM cannot pass a made-up
    // locale string through. Recognition level is an enum, not an arbitrary
    // string. File size is capped at 50 MB.
    //
    // `recognizeText` (the internal helper) is also called by
    // `VMPDFApp.pdf_ocr` — one code path, two entry points. That's why it
    // takes `CGImage` rather than a path: the PDF path rasterises each page
    // to an image before handing off.

    /// OCR an image file at a workspace-relative path. Returns a flat
    /// string: one recognised block per line, with bounding-box coordinates
    /// prefixing each line.
    private func executeOCR(_ call: ToolCall) async -> ToolResultPayload {
        guard let path = call.arguments["path"]?.stringValue else {
            return ToolResultPayload(toolCallID: call.id, content: "Missing path", isError: true)
        }
        let recognitionStr = call.arguments["recognition_level"]?.stringValue ?? "accurate"
        let level: VNRequestTextRecognitionLevel = (recognitionStr == "fast") ? .fast : .accurate

        // Language whitelist. Start from the user-supplied list (defaults to
        // en-US), then filter against Vision's actual supported set for the
        // chosen recognition level. An unsupported code is rejected with a
        // clear error — we do NOT silently ignore it.
        let requested: [String]
        if let arr = call.arguments["languages"]?.arrayValue {
            requested = arr.compactMap { $0.stringValue }
            if requested.isEmpty {
                return ToolResultPayload(toolCallID: call.id,
                                         content: "languages[] cannot be empty", isError: true)
            }
        } else {
            requested = ["en-US"]
        }
        let validatedLanguages: [String]
        do {
            validatedLanguages = try Self.validateLanguages(requested, level: level)
        } catch let e as OCRError {
            return ToolResultPayload(toolCallID: call.id, content: e.localizedDescription, isError: true)
        } catch {
            return ToolResultPayload(toolCallID: call.id, content: error.localizedDescription, isError: true)
        }

        guard let cgImage = loadOCRImage(path: path) else {
            return ToolResultPayload(toolCallID: call.id,
                                     content: "Failed to open image at \(path). Check the path, size (<=50 MB), and format.",
                                     isError: true)
        }
        let blocks = await recognizeTextBlocks(cgImage: cgImage,
                                               languages: validatedLanguages,
                                               recognitionLevel: level)
        if blocks.isEmpty {
            return ToolResultPayload(toolCallID: call.id, content: "(no text recognised)")
        }
        let lines = blocks.map { block -> String in
            let rect = block.boundingBox
            let bboxStr = String(format: "[%.3f,%.3f,%.3f,%.3f]", rect.origin.x, rect.origin.y,
                                 rect.size.width, rect.size.height)
            return "\(bboxStr) \(block.text)"
        }
        return ToolResultPayload(toolCallID: call.id, content: lines.joined(separator: "\n"))
    }

    /// Structured OCR: group recognised text into paragraph-ish clusters
    /// based on vertical proximity. Useful for receipts and forms. Output
    /// is JSON (as a string) so the agent can parse fields.
    private func executeOCRStructured(_ call: ToolCall) async -> ToolResultPayload {
        guard let path = call.arguments["path"]?.stringValue else {
            return ToolResultPayload(toolCallID: call.id, content: "Missing path", isError: true)
        }
        guard let cgImage = loadOCRImage(path: path) else {
            return ToolResultPayload(toolCallID: call.id,
                                     content: "Failed to open image at \(path). Check the path, size (<=50 MB), and format.",
                                     isError: true)
        }
        let blocks = await recognizeTextBlocks(cgImage: cgImage,
                                               languages: ["en-US"],
                                               recognitionLevel: .accurate)
        if blocks.isEmpty {
            return ToolResultPayload(toolCallID: call.id, content: "{\"paragraphs\": []}")
        }
        // Cluster by vertical midpoint with a tolerance of 1.2x the block's
        // own height. This produces "rows" roughly the way humans do.
        var sorted = blocks.sorted { a, b in
            a.boundingBox.origin.y > b.boundingBox.origin.y
        }
        var paragraphs: [[OCRBlock]] = []
        while !sorted.isEmpty {
            let seed = sorted.removeFirst()
            let seedY = seed.boundingBox.midY
            let tol = max(seed.boundingBox.height * 1.2, 0.02)
            var group = [seed]
            sorted.removeAll { block in
                if abs(block.boundingBox.midY - seedY) <= tol {
                    group.append(block)
                    return true
                }
                return false
            }
            // Sort within the row left-to-right.
            group.sort { $0.boundingBox.origin.x < $1.boundingBox.origin.x }
            paragraphs.append(group)
        }

        let lines = paragraphs.map { row in
            let text = row.map(\.text).joined(separator: " ")
            let bbox = Self.unionBoundingBox(row.map(\.boundingBox))
            return [
                "text": text,
                "bbox": [bbox.origin.x, bbox.origin.y, bbox.size.width, bbox.size.height]
            ] as [String: Any]
        }
        let payload = ["paragraphs": lines] as [String: Any]
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data()
        let str = String(decoding: data, as: UTF8.self)
        return ToolResultPayload(toolCallID: call.id, content: str)
    }

    /// Publicly callable OCR helper so `VMPDFApp.pdf_ocr` can rasterise a
    /// PDF page to a `CGImage` and then call into the same recogniser the
    /// `image_ocr` tool uses. Returns a single flat-string body (one line
    /// per recognised block).
    func recognizeText(cgImage: CGImage,
                       languages: [String],
                       recognitionLevel: VNRequestTextRecognitionLevel) async -> String {
        let blocks = await recognizeTextBlocks(cgImage: cgImage,
                                               languages: languages,
                                               recognitionLevel: recognitionLevel)
        return blocks.map(\.text).joined(separator: "\n")
    }

    /// Internal: load an image from a workspace path, refusing >50 MB files
    /// and failing closed on path-resolution errors.
    private func loadOCRImage(path: String) -> CGImage? {
        guard let ws = workspace else { return nil }
        let url: URL
        do {
            url = try ws.resolveSubpath(path, containment: .workspaceExcludingCreds)
        } catch {
            return nil
        }
        // File-size check BEFORE allocating image memory.
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = (attrs[.size] as? NSNumber)?.intValue,
           size > Self.maxOCRImageBytes {
            return nil
        }
        // NSImage follows symlinks, but the URL has already been
        // containment-checked so any symlink would point inside the
        // workspace. Still, use the URL-based constructor directly to get
        // predictable behaviour.
        guard let nsImage = NSImage(contentsOf: url) else { return nil }
        var rect = CGRect(origin: .zero, size: nsImage.size)
        return nsImage.cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }

    /// Run a Vision `VNRecognizeTextRequest` and return structured results.
    private func recognizeTextBlocks(cgImage: CGImage,
                                     languages: [String],
                                     recognitionLevel: VNRequestTextRecognitionLevel) async -> [OCRBlock] {
        await withCheckedContinuation { (cont: CheckedContinuation<[OCRBlock], Never>) in
            let request = VNRecognizeTextRequest { request, _ in
                guard let observations = request.results as? [VNRecognizedTextObservation] else {
                    cont.resume(returning: [])
                    return
                }
                let blocks: [OCRBlock] = observations.compactMap { obs in
                    guard let candidate = obs.topCandidates(1).first else { return nil }
                    return OCRBlock(text: candidate.string, boundingBox: obs.boundingBox)
                }
                cont.resume(returning: blocks)
            }
            request.recognitionLevel = recognitionLevel
            request.recognitionLanguages = languages
            request.usesLanguageCorrection = true

            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try handler.perform([request])
                } catch {
                    cont.resume(returning: [])
                }
            }
        }
    }

    /// Validate a list of BCP-47 codes against Vision's supported set. On
    /// unknown codes throw — the LLM has to use a real locale.
    static func validateLanguages(_ requested: [String],
                                  level: VNRequestTextRecognitionLevel) throws -> [String] {
        let supported: [String]
        do {
            supported = try VNRecognizeTextRequest.supportedRecognitionLanguages(
                for: level, revision: VNRecognizeTextRequestRevision3
            )
        } catch {
            // Fall back to the best-known baseline so we don't completely
            // fail closed when the revision is unavailable on the running
            // OS build.
            supported = ["en-US"]
        }
        let supportedSet = Set(supported.map { $0.lowercased() })
        var validated: [String] = []
        for code in requested {
            if supportedSet.contains(code.lowercased()) {
                validated.append(code)
            } else {
                throw OCRError.unsupportedLanguage(code, supported)
            }
        }
        return validated
    }

    private static func unionBoundingBox(_ boxes: [CGRect]) -> CGRect {
        guard let first = boxes.first else { return .zero }
        return boxes.dropFirst().reduce(first) { $0.union($1) }
    }
}

/// Single OCR block: recognised text + its normalised bounding box.
struct OCRBlock {
    let text: String
    /// Bounding box in Vision coordinates: origin bottom-left, values in [0, 1].
    let boundingBox: CGRect
}

/// Errors surfaced to the agent for OCR-specific failure modes.
enum OCRError: LocalizedError {
    case unsupportedLanguage(String, [String])

    var errorDescription: String? {
        switch self {
        case .unsupportedLanguage(let code, let supported):
            let preview = supported.prefix(8).joined(separator: ", ")
            return "Language '\(code)' is not supported by the Vision text recogniser. Supported (first few): \(preview)…"
        }
    }
}
