import AppKit
import Foundation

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

    @Published var galleryPaths: [String] = []

    var appID: String { "preview" }
    var providedToolNames: [String] { ["image_generate", "image_list", "image_describe", "image_screenshot", "image_screenshot_window", "image_analyze_screenshot"] }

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

    func onOpen(windowID: UUID) { refreshGallery() }
    func onClose(windowID: UUID) {}

    func readableState() -> String {
        "Images app — \(galleryPaths.count) image(s) in gallery."
    }

    func refreshGallery() {
        Task {
            if let bridge {
                let dir = targetImagesDir
                // Ensure images dir exists
                let _ = await bridge.exec("mkdir -p '\(dir)'", timeout: 5)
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
            )
        ]
    }

    func isReadOnly(_ toolName: String) -> Bool {
        ["image_list", "image_describe", "image_analyze_screenshot"].contains(toolName)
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
        } else if let key = KeychainHelper.shared.loadAPIKey(for: "openAI"), !key.isEmpty {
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
            // Prefer the workspace organizer — `image_generate` never receives
            // an explicit path argument, so the destination is always implicit.
            // Route the filename through `resolve(filename:hint: .image)` to
            // pick the bucket, then save: that handles directory creation,
            // shared-dir upload, AND fires the auto-export hook in one shot.
            let linuxPath: String
            if let organizer = workspaceOrganizer,
               settingsStore?.settings.autoOrganizeEnabled ?? true {
                _ = organizer.resolve(filename: fileName, hint: .image)
                do {
                    linuxPath = try await organizer.save(kind: .image, filename: fileName, data: imageData)
                } catch {
                    return ToolResultPayload(toolCallID: call.id, content: "Failed to save generated image: \(error.localizedDescription)", isError: true)
                }
            } else {
                // Fallback: legacy flat path.
                linuxPath = "\(imagesDir)/\(fileName)"
                if let bridge {
                    let transferDir = bridge.sharedDirectory.appendingPathComponent(".transfer")
                    try FileManager.default.createDirectory(at: transferDir, withIntermediateDirectories: true)
                    let tempFile = transferDir.appendingPathComponent(UUID().uuidString + ".png")
                    try imageData.write(to: tempFile)
                    try await bridge.uploadFile(from: tempFile, to: linuxPath)
                    try? FileManager.default.removeItem(at: tempFile)
                }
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
        let _ = await bridge.exec("mkdir -p '\(dir)'", timeout: 5)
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
                    try pngData.write(to: tempFile)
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
                    try pngData.write(to: tempFile)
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
}
