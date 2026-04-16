import Foundation

enum TaskAction: String, Codable, CaseIterable, Identifiable {
    case openApp, openURL, typeText, pressShortcut, wait, readPage, askAssistant, copyToClipboard
    var id: String { rawValue }
    var title: String {
        switch self {
        case .openApp: return "Open App"; case .openURL: return "Open URL"; case .typeText: return "Type Text"
        case .pressShortcut: return "Shortcut"; case .wait: return "Wait"; case .readPage: return "Read Page"
        case .askAssistant: return "Ask Biscuits"; case .copyToClipboard: return "Copy"
        }
    }
    var systemImage: String {
        switch self {
        case .openApp: return "app.badge"; case .openURL: return "globe"; case .typeText: return "keyboard"
        case .pressShortcut: return "command"; case .wait: return "timer"; case .readPage: return "doc.text.magnifyingglass"
        case .askAssistant: return "bubble.left"; case .copyToClipboard: return "doc.on.clipboard"
        }
    }
}

struct TaskStep: Identifiable, Codable, Equatable {
    let id: UUID; var action: TaskAction; var parameters: [String: String]
    init(id: UUID = UUID(), action: TaskAction, parameters: [String: String] = [:]) {
        self.id = id; self.action = action; self.parameters = parameters
    }
}

struct SavedTask: Identifiable, Codable, Equatable {
    let id: UUID; var name: String; var description: String; var steps: [TaskStep]
    var systemImage: String; var createdAt: Date; var lastRunAt: Date?
    init(id: UUID = UUID(), name: String, description: String = "", steps: [TaskStep] = [],
         systemImage: String = "bolt.circle", createdAt: Date = Date(), lastRunAt: Date? = nil) {
        self.id = id; self.name = name; self.description = description; self.steps = steps
        self.systemImage = systemImage; self.createdAt = createdAt; self.lastRunAt = lastRunAt
    }
}

actor SavedTaskStore {
    static let shared = SavedTaskStore()
    private let dir: URL
    init(base: URL = BiscuitsStorage.directory(named: "v2/SavedTasks")) {
        self.dir = base; try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    func save(_ t: SavedTask) throws { try BiscuitsStorage.makeEncoder().encode(t).write(to: dir.appendingPathComponent("\(t.id.uuidString).json"), options: .atomic) }
    func loadAll() -> [SavedTask] {
        (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles))?
            .filter { $0.pathExtension == "json" }.compactMap { try? Data(contentsOf: $0) }
            .compactMap { try? BiscuitsStorage.makeDecoder().decode(SavedTask.self, from: $0) }
            .sorted { $0.createdAt > $1.createdAt } ?? []
    }
    func delete(id: UUID) { try? FileManager.default.removeItem(at: dir.appendingPathComponent("\(id.uuidString).json")) }
}
