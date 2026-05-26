import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// In v2, "plugins" and "VM apps" are the same thing.
/// Installing a plugin = installing an app in the virtual computer.
/// This file bridges the plugin system vocabulary with the VM app system.

// MARK: - App Install State

struct VMAppInstallState: Codable, Equatable, Identifiable {
    var id: String { appID }
    let appID: String
    var isInstalled: Bool
    var installedAt: Date

    init(appID: String, isInstalled: Bool = true, installedAt: Date = Date()) {
        self.appID = appID; self.isInstalled = isInstalled; self.installedAt = installedAt
    }
}

// MARK: - App Store (plugin store equivalent)

@MainActor
final class VMAppStore: ObservableObject {
    @Published private(set) var allApps: [VMAppDescriptor] = []
    @Published private(set) var installStates: [VMAppInstallState] = []

    private let stateURL: URL

    init(baseDirectory: URL = BiscuitsStorage.directory(named: "v2/Apps")) {
        self.stateURL = baseDirectory.appendingPathComponent("app-states.json")
        loadStates()
        allApps = VMAppRegistry.builtInApps
        ensureBuiltInsInstalled()
    }

    var installedApps: [VMAppDescriptor] {
        let installed = Set(installStates.filter(\.isInstalled).map(\.appID))
        return allApps.filter { installed.contains($0.id) }
    }

    func isInstalled(_ appID: String) -> Bool {
        installStates.first(where: { $0.appID == appID })?.isInstalled ?? false
    }

    func setInstalled(_ installed: Bool, appID: String) {
        if let idx = installStates.firstIndex(where: { $0.appID == appID }) {
            installStates[idx].isInstalled = installed
        } else {
            installStates.append(VMAppInstallState(appID: appID, isInstalled: installed))
        }
        saveStates()
    }

    func descriptor(for appID: String) -> VMAppDescriptor? {
        allApps.first { $0.id == appID }
    }

    /// Register a third-party app descriptor (e.g. from a plugin bundle).
    func registerExternalApp(_ descriptor: VMAppDescriptor) {
        if !allApps.contains(where: { $0.id == descriptor.id }) {
            allApps.append(descriptor)
        }
        if !installStates.contains(where: { $0.appID == descriptor.id }) {
            installStates.append(VMAppInstallState(appID: descriptor.id, isInstalled: true))
        }
        saveStates()
    }

    private func ensureBuiltInsInstalled() {
        var changed = false
        for app in VMAppRegistry.builtInApps {
            if !installStates.contains(where: { $0.appID == app.id }) {
                installStates.append(VMAppInstallState(appID: app.id))
                changed = true
            }
        }
        if changed { saveStates() }
    }

    private func loadStates() {
        guard let data = try? Data(contentsOf: stateURL),
              let decoded = try? BiscuitsStorage.makeDecoder().decode([VMAppInstallState].self, from: data) else { return }
        installStates = decoded
    }

    private func saveStates() {
        guard let data = try? BiscuitsStorage.makeEncoder().encode(installStates) else { return }
        do {
            let oldMask = umask(0o077)
            defer { umask(oldMask) }
            try? data.write(to: stateURL, options: .atomic)
        }
        try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: stateURL.path)
    }
}

// MARK: - App Gallery (future third-party apps / community MCP servers)

enum VMAppGallery {
    struct Entry: Identifiable, Equatable {
        let id: String
        let name: String
        let summary: String
        let systemImage: String
        let category: VMAppCategory
        let mcpPackageID: String?
    }

    static let community: [Entry] = [
        Entry(id: "github", name: "GitHub", summary: "Browse repos, issues, and PRs",
              systemImage: "chevron.left.forwardslash.chevron.right", category: .development,
              mcpPackageID: "@modelcontextprotocol/server-github"),
        Entry(id: "slack", name: "Slack", summary: "Read and send messages",
              systemImage: "number", category: .communication,
              mcpPackageID: "@modelcontextprotocol/server-slack"),
        Entry(id: "notion", name: "Notion", summary: "Read and edit Notion pages",
              systemImage: "doc.richtext", category: .productivity,
              mcpPackageID: "@modelcontextprotocol/server-notion"),
        Entry(id: "sqlite", name: "Database", summary: "Query local SQLite databases",
              systemImage: "cylinder", category: .development,
              mcpPackageID: "@modelcontextprotocol/server-sqlite"),
        Entry(id: "memory", name: "Memory", summary: "Persistent memory across sessions",
              systemImage: "brain", category: .utility,
              mcpPackageID: "@modelcontextprotocol/server-memory"),
        Entry(id: "calendar", name: "Calendar", summary: "View and create calendar events",
              systemImage: "calendar", category: .productivity, mcpPackageID: nil),
        Entry(id: "email", name: "Email", summary: "Read and compose emails",
              systemImage: "envelope", category: .communication, mcpPackageID: nil),
    ]
}
