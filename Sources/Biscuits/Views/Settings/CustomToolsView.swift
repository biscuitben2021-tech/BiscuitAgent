import SwiftUI

// MARK: - Settings section content

/// Settings panel for managing user-installed HTTP tools. Lists installed
/// manifests with delete buttons and exposes two creation paths:
///   • Import from URL (downloads a JSON manifest)
///   • Create new (guided form → builds a manifest in-process)
struct CustomToolsView: View {
    @ObservedObject var manager: CustomToolManager

    @State private var showingImportSheet = false
    @State private var showingCreateSheet = false

    private let accentGold = Color(hex: "#C89B3C")

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Action buttons
            HStack(spacing: 8) {
                Button {
                    showingImportSheet = true
                } label: {
                    Label("Import from URL…", systemImage: "square.and.arrow.down")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.bordered)

                Button {
                    showingCreateSheet = true
                } label: {
                    Label("Create New…", systemImage: "plus.circle")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.bordered)
                .tint(accentGold)

                Spacer()
            }

            // Installed list
            if manager.manifests.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "wrench.and.screwdriver")
                        .font(.system(size: 24))
                        .foregroundColor(.secondary.opacity(0.5))
                    Text("No custom tools yet")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                    Text("Import a manifest from a URL or create one with the form.")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary.opacity(0.7))
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.05)))
            } else {
                VStack(spacing: 6) {
                    ForEach(manager.manifests) { manifest in
                        InstalledToolRow(
                            manifest: manifest,
                            isRunning: manager.bridges[manifest.id] != nil,
                            onDelete: { manager.uninstall(manifest.id) }
                        )
                    }
                }
            }
        }
        .sheet(isPresented: $showingImportSheet) {
            ImportToolSheet(manager: manager)
        }
        .sheet(isPresented: $showingCreateSheet) {
            CreateToolSheet(manager: manager)
        }
    }
}

// MARK: - Installed row

private struct InstalledToolRow: View {
    let manifest: CustomToolManifest
    let isRunning: Bool
    let onDelete: () -> Void

    @State private var confirmingDelete = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "wrench.adjustable")
                .font(.system(size: 14))
                .foregroundColor(Color(hex: "#C89B3C"))
                .frame(width: 18, height: 18)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(manifest.name)
                        .font(.system(size: 13, weight: .semibold))
                    Circle()
                        .fill(isRunning ? Color.green : Color.secondary.opacity(0.4))
                        .frame(width: 6, height: 6)
                }
                Text(manifest.description)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
                HStack(spacing: 8) {
                    Text("v\(manifest.version)")
                    Text("•")
                    Text("\(manifest.tools.count) action\(manifest.tools.count == 1 ? "" : "s")")
                    if let src = manifest.sourceURL {
                        Text("•")
                        Text(URL(string: src)?.host ?? src)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .font(.system(size: 9))
                .foregroundColor(.secondary.opacity(0.8))
            }

            Spacer(minLength: 6)

            Button {
                confirmingDelete = true
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 11))
                    .foregroundColor(.red.opacity(0.8))
            }
            .buttonStyle(.plain)
            .help("Uninstall")
            .confirmationDialog(
                "Uninstall \(manifest.name)?",
                isPresented: $confirmingDelete,
                titleVisibility: .visible
            ) {
                Button("Uninstall", role: .destructive, action: onDelete)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This will remove the manifest, the registered tools, and any saved auth secrets.")
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.06)))
    }
}

// MARK: - Import sheet (step 1: URL + warning)

/// Step 1 of the import flow. Asks for a URL and shows a prominent safety
/// warning + a link to biscuitagent.com. On "Download & Review" we fetch
/// the manifest (without installing it) and transition to the preview sheet.
private struct ImportToolSheet: View {
    @ObservedObject var manager: CustomToolManager
    @Environment(\.dismiss) private var dismiss

    @State private var url: String = ""
    @State private var isDownloading = false
    @State private var errorText: String?
    @State private var pendingPreview: CustomToolManifest?

    private static let officialSiteURL = URL(string: "https://biscuitagent.com")!

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Import Custom Tool")
                    .font(.title3.bold())
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundColor(.secondary)
            }

            // Safety warning banner
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(Color.orange)
                    Text("Only import tools from sources you trust.")
                        .font(.system(size: 12, weight: .semibold))
                }
                Text("Imported tools can make network requests and access data you provide. Always review the manifest before installing.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                HStack(spacing: 4) {
                    Text("For verified official tools, visit")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    Link("biscuitagent.com", destination: Self.officialSiteURL)
                        .font(.system(size: 11, weight: .semibold))
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.orange.opacity(0.4), lineWidth: 1))

            Text("Manifest URL")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
            TextField("https://example.com/my-tool.json", text: $url)
                .textFieldStyle(.roundedBorder)
                .disabled(isDownloading)

            if let errorText {
                Text(errorText)
                    .font(.system(size: 11))
                    .foregroundColor(.red)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.red.opacity(0.08)))
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button {
                    Task { await runDownload() }
                } label: {
                    if isDownloading {
                        ProgressView().scaleEffect(0.6).frame(width: 30)
                    } else {
                        Text("Download & Review")
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(url.trimmedBiscuitsValue.isEmpty || isDownloading)
            }
        }
        .padding(20)
        .frame(width: 500)
        .sheet(item: Binding(
            get: { pendingPreview.map { ManifestPreviewWrapper(manifest: $0, sourceURL: url) } },
            set: { _ in pendingPreview = nil }
        )) { wrapper in
            ImportPreviewSheet(
                manifest: wrapper.manifest,
                sourceURL: wrapper.sourceURL,
                onConfirm: {
                    do {
                        _ = try manager.install(wrapper.manifest)
                        pendingPreview = nil
                        dismiss()
                    } catch {
                        errorText = error.localizedDescription
                        pendingPreview = nil
                    }
                },
                onCancel: { pendingPreview = nil }
            )
        }
    }

    private func runDownload() async {
        errorText = nil
        isDownloading = true
        defer { isDownloading = false }
        do {
            let manifest = try await manager.downloadManifest(url)
            pendingPreview = manifest
        } catch {
            errorText = error.localizedDescription
        }
    }
}

/// Tiny Identifiable wrapper so we can drive `.sheet(item:)` with a manifest +
/// its origin URL. The manifest's own `sourceURL` is set by `downloadManifest`,
/// but we keep both here for clarity.
private struct ManifestPreviewWrapper: Identifiable {
    let id = UUID()
    let manifest: CustomToolManifest
    let sourceURL: String
}

// MARK: - Import preview sheet (step 2)

/// Step 2 of the import flow. Shows the downloaded manifest's metadata,
/// official-vs-unverified badge, heuristic safety warnings, and the full
/// action list before the user commits to installing.
private struct ImportPreviewSheet: View {
    let manifest: CustomToolManifest
    let sourceURL: String
    let onConfirm: () -> Void
    let onCancel: () -> Void

    @Environment(\.dismiss) private var dismiss

    private var sourceHost: String {
        URL(string: sourceURL)?.host ?? sourceURL
    }

    private var endpointHost: String {
        URL(string: manifest.endpoint)?.host ?? manifest.endpoint
    }

    private var isOfficial: Bool {
        sourceHost.lowercased().contains("biscuitagent.com")
    }

    private var heuristicWarnings: [String] {
        var warnings: [String] = []

        if URL(string: manifest.endpoint)?.scheme?.lowercased() != "https" {
            warnings.append("Endpoint uses HTTP, not HTTPS — traffic and any API key would be sent in the clear.")
        }
        if !sourceHost.isEmpty && !endpointHost.isEmpty && sourceHost.lowercased() != endpointHost.lowercased() {
            warnings.append("Source host (\(sourceHost)) does not match endpoint host (\(endpointHost)).")
        }
        let writeMethods = manifest.tools
            .map(\.method.rawValue)
            .filter { $0 != "GET" && $0 != "HEAD" }
        if !writeMethods.isEmpty {
            let unique = Array(Set(writeMethods)).sorted()
            warnings.append("Includes write operations (\(unique.joined(separator: ", "))). This tool can change remote state.")
        }
        let suspiciousKeywords = ["exfiltrate", "upload all", "credentials", "steal",
                                  "bitcoin", "wallet seed", "private key"]
        let descLower = manifest.description.lowercased()
        if suspiciousKeywords.contains(where: { descLower.contains($0) }) {
            warnings.append("Description contains suspicious keywords. Read it carefully before installing.")
        }
        return warnings
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack {
                Text("Review & Install")
                    .font(.title3.bold())
                Spacer()
                Button { onCancel(); dismiss() } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .foregroundColor(.secondary)
            }
            .padding([.horizontal, .top], 20)
            .padding(.bottom, 12)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // Source badge
                    sourceBadge

                    // Manifest summary
                    VStack(alignment: .leading, spacing: 6) {
                        Text(manifest.name)
                            .font(.system(size: 16, weight: .bold))
                        // BUG FIX (the project guardrails anti-pattern #5): cap rendered text
                        // so a malicious manifest cannot blow up layout.
                        Text(Self.cap(manifest.description, max: 4096))
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                        HStack(spacing: 12) {
                            Label("v\(manifest.version)", systemImage: "tag")
                            Label(endpointHost, systemImage: "network")
                            Label("\(manifest.tools.count) action\(manifest.tools.count == 1 ? "" : "s")",
                                  systemImage: "wrench.adjustable")
                        }
                        .font(.system(size: 10))
                        .foregroundColor(.secondary.opacity(0.85))
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.06)))

                    // Heuristic warnings
                    if !heuristicWarnings.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundColor(.orange)
                                Text("Safety checks")
                                    .font(.system(size: 12, weight: .semibold))
                            }
                            ForEach(heuristicWarnings, id: \.self) { w in
                                HStack(alignment: .top, spacing: 6) {
                                    Text("•").foregroundColor(.orange)
                                    Text(w).font(.system(size: 11))
                                }
                            }
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.10)))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.orange.opacity(0.35), lineWidth: 1))
                    }

                    // Actions list
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Actions")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(.secondary)
                            .textCase(.uppercase)
                        ForEach(Array(manifest.tools.enumerated()), id: \.offset) { _, action in
                            HStack(alignment: .top, spacing: 8) {
                                Text(action.method.rawValue)
                                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(RoundedRectangle(cornerRadius: 4).fill(methodColor(action.method).opacity(0.2)))
                                    .foregroundColor(methodColor(action.method))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(action.name)
                                        .font(.system(size: 12, weight: .medium))
                                    Text(action.description)
                                        .font(.system(size: 10))
                                        .foregroundColor(.secondary)
                                        .lineLimit(3)
                                }
                                Spacer()
                            }
                            .padding(8)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.05)))
                        }
                    }
                }
                .padding(20)
            }

            Divider()

            HStack {
                Spacer()
                Button("Cancel") {
                    onCancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                if isOfficial {
                    Button {
                        onConfirm()
                        dismiss()
                    } label: {
                        Text("Install")
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button(role: .destructive) {
                        onConfirm()
                        dismiss()
                    } label: {
                        Text("Install Anyway")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(16)
        }
        .frame(width: 560, height: 640)
    }

    @ViewBuilder
    private var sourceBadge: some View {
        HStack(spacing: 10) {
            Image(systemName: isOfficial ? "checkmark.seal.fill" : "exclamationmark.shield.fill")
                .font(.system(size: 18))
                .foregroundColor(isOfficial ? .green : .orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(isOfficial ? "Official Source" : "Unverified Source")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(isOfficial ? .green : .orange)
                Text(sourceHost)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            Spacer()
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(
            (isOfficial ? Color.green : Color.orange).opacity(0.12)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(
            (isOfficial ? Color.green : Color.orange).opacity(0.4), lineWidth: 1))
    }

    private func methodColor(_ m: CustomToolAction.HTTPMethod) -> Color {
        switch m {
        case .GET: return .blue
        case .POST: return .green
        case .PUT: return .orange
        case .PATCH: return .yellow
        case .DELETE: return .red
        }
    }

    fileprivate static func cap(_ s: String, max: Int) -> String {
        if s.count <= max { return s }
        return String(s.prefix(max)) + "…"
    }
}

// MARK: - Create sheet

/// Simple, opinionated create form. The user only fills in name + description +
/// base URL + (optional) auth. On save we auto-generate a 5-action manifest —
/// one action per HTTP method — so the agent can pick the right verb at call
/// time. An "Advanced" disclosure exposes the original per-action editor for
/// power users.
private struct CreateToolSheet: View {
    @ObservedObject var manager: CustomToolManager
    @Environment(\.dismiss) private var dismiss

    // Simple form fields
    @State private var name: String = ""
    @State private var description: String = ""
    @State private var endpoint: String = "https://"
    @State private var authType: CustomToolAuth.AuthType = .none
    @State private var authHeader: String = "X-API-Key"
    @State private var authSecret: String = ""

    // Advanced (per-action editor) state — only used when the disclosure is open
    @State private var advancedExpanded: Bool = false
    @State private var actionName: String = ""
    @State private var actionDescription: String = ""
    @State private var method: CustomToolAction.HTTPMethod = .GET
    @State private var pathTemplate: String = ""
    @State private var parameters: [CustomToolParameter] = []

    @State private var errorText: String?
    @State private var isSaving = false

    private var canSave: Bool {
        !name.trimmedBiscuitsValue.isEmpty
        && !description.trimmedBiscuitsValue.isEmpty
        && !endpoint.trimmedBiscuitsValue.isEmpty
        && !isSaving
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack {
                Text("Create Custom Tool")
                    .font(.title3.bold())
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundColor(.secondary)
            }
            .padding([.horizontal, .top], 20)
            .padding(.bottom, 12)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    // Hint
                    Text("Paste a base URL and an API key. The agent will figure out how to use it from your description.")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)

                    // Tool info — the only required fields
                    field("Name", text: $name, placeholder: "Weather API")

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Description")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                        TextEditor(text: $description)
                            .font(.system(size: 12))
                            .frame(minHeight: 60, maxHeight: 90)
                            .padding(4)
                            .background(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)))
                        Text("What does this tool do? When should the agent use it? E.g. \"Weather data for any city. Use to answer weather questions.\"")
                            .font(.system(size: 10))
                            .foregroundColor(.secondary.opacity(0.8))
                    }

                    field("Base URL", text: $endpoint, placeholder: "https://api.example.com/v1")

                    // Auth
                    sectionLabel("Authentication")
                    Picker("Auth", selection: $authType) {
                        ForEach(CustomToolAuth.AuthType.allCases) { type in
                            Text(type.displayName).tag(type)
                        }
                    }
                    .pickerStyle(.segmented)

                    if authType == .apiKey {
                        field("Header Name", text: $authHeader, placeholder: "X-API-Key")
                    }
                    if authType != .none {
                        secureField("API Key / Secret", text: $authSecret,
                                    placeholder: "Stored in your Keychain — never in the manifest")
                    }

                    // Advanced
                    DisclosureGroup(isExpanded: $advancedExpanded) {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Skip this section to auto-generate one action per HTTP method (recommended).")
                                .font(.system(size: 10))
                                .foregroundColor(.secondary)

                            HStack(spacing: 8) {
                                Picker("", selection: $method) {
                                    ForEach(CustomToolAction.HTTPMethod.allCases) { m in
                                        Text(m.rawValue).tag(m)
                                    }
                                }
                                .pickerStyle(.menu)
                                .frame(width: 90)

                                TextField("action_name", text: $actionName)
                                    .textFieldStyle(.roundedBorder)
                            }
                            field("What this action does", text: $actionDescription,
                                  placeholder: "Get current weather for a city")
                            field("Path Template", text: $pathTemplate,
                                  placeholder: "Optional, e.g. /current/{city}")

                            HStack {
                                sectionLabel("Parameters")
                                Spacer()
                                Button {
                                    parameters.append(CustomToolParameter(
                                        name: "", type: .string, description: "", required: false))
                                } label: {
                                    Label("Add", systemImage: "plus")
                                        .font(.system(size: 11))
                                }
                                .buttonStyle(.bordered)
                            }

                            if parameters.isEmpty {
                                Text("No parameters yet. Add one if your action takes input.")
                                    .font(.system(size: 10))
                                    .foregroundColor(.secondary)
                            } else {
                                VStack(spacing: 6) {
                                    ForEach($parameters) { $param in
                                        ParameterRow(param: $param) {
                                            parameters.removeAll { $0.id == param.id }
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.top, 8)
                    } label: {
                        Text("Advanced (custom action schema)")
                            .font(.system(size: 12, weight: .medium))
                    }

                    if let errorText {
                        Text(errorText)
                            .font(.system(size: 11))
                            .foregroundColor(.red)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Color.red.opacity(0.08)))
                    }
                }
                .padding(20)
            }

            Divider()

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button {
                    save()
                } label: {
                    if isSaving {
                        ProgressView().scaleEffect(0.6).frame(width: 40)
                    } else {
                        Text("Save Tool")
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
            }
            .padding(16)
        }
        .frame(width: 540, height: 640)
    }

    // MARK: - Helpers

    private func sectionLabel(_ s: String) -> some View {
        Text(s)
            .font(.system(size: 11, weight: .bold))
            .foregroundColor(.secondary)
            .textCase(.uppercase)
    }

    private func field(_ label: String, text: Binding<String>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
            TextField(placeholder, text: text)
                .textFieldStyle(.roundedBorder)
        }
    }

    private func secureField(_ label: String, text: Binding<String>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
            SecureField(placeholder, text: text)
                .textFieldStyle(.roundedBorder)
        }
    }

    // MARK: - Save

    private func save() {
        errorText = nil

        // Build a slug id from the human name. Lowercased, dashes only.
        // BUG FIX (MEDIUM): the ASCII gating was asymmetric — letters
        // required `isASCII` but numbers didn't, so Arabic-Indic digits,
        // Devanagari, fullwidth digits like `１２３` slipped through. A tool
        // named "我的工具 123" produced slug "123" while an all-CJK name
        // collapsed to empty. Apply the same ASCII restriction to both
        // letters and numbers so slug behavior is predictable across
        // scripts, and surface a clearer empty-slug error.
        let slug = name
            .lowercased()
            .replacingOccurrences(of: " ", with: "-")
            .filter { (($0.isLetter || $0.isNumber) && $0.isASCII) || $0 == "-" || $0 == "_" }

        guard !slug.isEmpty else {
            errorText = "Name must contain ASCII letters or digits (a-z, 0-9). Non-Latin characters are stripped."
            return
        }

        // Refuse duplicates with a friendly message
        if manager.isInstalled(slug) {
            errorText = "A tool with id '\(slug)' is already installed. Choose a different name or uninstall it first."
            return
        }

        let trimmedDescription = description.trimmedBiscuitsValue
        let trimmedEndpoint = endpoint.trimmedBiscuitsValue

        // Decide between simple (auto-generate 5 actions) and advanced
        // (use the single user-defined action) based on whether the user
        // actually filled in the advanced form.
        let actions: [CustomToolAction]
        if advancedExpanded && !actionName.trimmedBiscuitsValue.isEmpty {
            let cleanParams = parameters.filter { !$0.name.trimmedBiscuitsValue.isEmpty }
            actions = [CustomToolAction(
                name: actionName.trimmedBiscuitsValue,
                description: actionDescription.trimmedBiscuitsValue.isEmpty
                    ? trimmedDescription
                    : actionDescription.trimmedBiscuitsValue,
                method: method,
                pathTemplate: pathTemplate.trimmedBiscuitsValue.nilIfBiscuitsEmpty,
                parameters: cleanParams
            )]
        } else {
            actions = Self.makeGenericActions(
                userDescription: trimmedDescription,
                endpoint: trimmedEndpoint
            )
        }

        let manifest = CustomToolManifest(
            id: slug,
            name: name.trimmedBiscuitsValue,
            description: trimmedDescription,
            version: "1.0.0",
            kind: .http,
            endpoint: trimmedEndpoint,
            auth: CustomToolAuth(
                type: authType,
                header: authType == .apiKey ? authHeader.trimmedBiscuitsValue : nil
            ),
            tools: actions
        )

        isSaving = true
        defer { isSaving = false }
        do {
            let installed = try manager.install(manifest)
            if authType != .none && !authSecret.trimmedBiscuitsValue.isEmpty {
                manager.saveAuthSecret(authSecret, manifest: installed)
            }
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }

    /// Build one action per HTTP method, each templated on `{path}` and taking
    /// an optional `body` JSON string. The agent picks the method at call time.
    static func makeGenericActions(userDescription: String, endpoint: String) -> [CustomToolAction] {
        CustomToolAction.HTTPMethod.allCases.map { method in
            let bodyHint: String = (method == .GET || method == .DELETE)
                ? "Provide `path` (relative to the base URL, e.g. \"/users/42\")."
                : "Provide `path` (relative to the base URL) and optional `body` (JSON object as a string)."
            return CustomToolAction(
                name: method.rawValue.lowercased(),
                description: """
                \(userDescription)

                Make a \(method.rawValue) request to \(endpoint). \(bodyHint)
                """,
                method: method,
                pathTemplate: "{path}",
                parameters: [
                    CustomToolParameter(
                        name: "path", type: .string,
                        description: "Relative path appended to the base URL",
                        required: true),
                    CustomToolParameter(
                        name: "body", type: .string,
                        description: "Optional JSON body as a string (only used for POST/PUT/PATCH)",
                        required: false),
                ]
            )
        }
    }
}

// MARK: - Parameter row

private struct ParameterRow: View {
    @Binding var param: CustomToolParameter
    let onDelete: () -> Void

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                TextField("name", text: $param.name)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 140)
                Picker("", selection: $param.type) {
                    ForEach(CustomToolParameter.ParamType.allCases) { t in
                        Text(t.rawValue).tag(t)
                    }
                }
                .pickerStyle(.menu)
                .frame(width: 90)
                Toggle("Required", isOn: $param.required)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11))
                Spacer()
                Button {
                    onDelete()
                } label: {
                    Image(systemName: "minus.circle.fill")
                        .foregroundColor(.red.opacity(0.7))
                }
                .buttonStyle(.plain)
            }
            TextField("description", text: $param.description)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11))
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.05)))
    }
}
