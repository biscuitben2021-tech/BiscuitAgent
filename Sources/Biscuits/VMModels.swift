import Foundation
import CoreGraphics

// MARK: - VM Window

enum VMWindowState: String, Codable, Equatable {
    case normal, minimized, maximized
}

struct VMWindowFrame: Codable, Equatable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    init(x: Double = 80, y: Double = 60, width: Double = 600, height: Double = 400) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }

    var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

struct VMWindow: Identifiable, Codable, Equatable {
    let id: UUID
    var appID: String
    var title: String
    var frame: VMWindowFrame
    var state: VMWindowState
    var isActive: Bool
    var zIndex: Int
    var openedAt: Date

    init(id: UUID = UUID(), appID: String, title: String, frame: VMWindowFrame = VMWindowFrame(),
         state: VMWindowState = .normal, isActive: Bool = true, zIndex: Int = 0, openedAt: Date = Date()) {
        self.id = id; self.appID = appID; self.title = title; self.frame = frame
        self.state = state; self.isActive = isActive; self.zIndex = zIndex; self.openedAt = openedAt
    }
}

// MARK: - VM App Descriptor

struct VMAppDescriptor: Identifiable, Codable, Equatable {
    let id: String
    var name: String
    var systemImage: String
    var colorHex: String
    var category: VMAppCategory
    var isBuiltIn: Bool
    var isInstalled: Bool
    var defaultWindowSize: VMWindowFrame

    init(id: String, name: String, systemImage: String, colorHex: String = "#C89B3C",
         category: VMAppCategory = .utility, isBuiltIn: Bool = true, isInstalled: Bool = true,
         defaultWindowSize: VMWindowFrame = VMWindowFrame()) {
        self.id = id; self.name = name; self.systemImage = systemImage; self.colorHex = colorHex
        self.category = category; self.isBuiltIn = isBuiltIn; self.isInstalled = isInstalled
        self.defaultWindowSize = defaultWindowSize
    }
}

enum VMAppCategory: String, Codable, CaseIterable {
    case system, productivity, development, communication, utility
    var title: String { rawValue.capitalized }
}

// MARK: - VM Notification

struct VMNotification: Identifiable, Codable, Equatable {
    let id: UUID
    let appID: String
    let title: String
    let body: String
    let timestamp: Date
    var isRead: Bool

    init(id: UUID = UUID(), appID: String, title: String, body: String,
         timestamp: Date = Date(), isRead: Bool = false) {
        self.id = id; self.appID = appID; self.title = title; self.body = body
        self.timestamp = timestamp; self.isRead = isRead
    }
}

// MARK: - VM Clipboard

struct VMClipboard: Codable, Equatable {
    var text: String = ""
    var updatedAt: Date = Date()
    var source: String = ""

    mutating func copy(_ text: String, from source: String) {
        self.text = text; self.updatedAt = Date(); self.source = source
    }
}

// MARK: - VM Activity Log

enum VMActivityKind: String, Codable {
    case appOpened = "app_opened"
    case appClosed = "app_closed"
    case fileCreated = "file_created"
    case fileModified = "file_modified"
    case fileDeleted = "file_deleted"
    case toolCalled = "tool_called"
    case toolResult = "tool_result"
    case userAction = "user_action"
    case agentAction = "agent_action"
    case notification
    case error
}

struct VMActivityEntry: Identifiable, Codable, Equatable {
    let id: UUID
    let kind: VMActivityKind
    let appID: String?
    let title: String
    let detail: String
    let timestamp: Date

    init(id: UUID = UUID(), kind: VMActivityKind, appID: String? = nil,
         title: String, detail: String, timestamp: Date = Date()) {
        self.id = id; self.kind = kind; self.appID = appID
        self.title = title; self.detail = detail; self.timestamp = timestamp
    }
}

// MARK: - VM File Node

struct VMFileNode: Identifiable, Codable, Equatable, Hashable {
    let path: String
    let name: String
    let isDirectory: Bool
    var children: [VMFileNode]?
    let permissions: String?
    let owner: String?
    let fileSize: Int64?
    let modifiedAt: Date?

    var id: String { path }

    init(path: String, name: String, isDirectory: Bool, children: [VMFileNode]? = nil,
         permissions: String? = nil, owner: String? = nil,
         fileSize: Int64? = nil, modifiedAt: Date? = nil) {
        self.path = path; self.name = name; self.isDirectory = isDirectory
        self.children = children; self.permissions = permissions; self.owner = owner
        self.fileSize = fileSize; self.modifiedAt = modifiedAt
    }
}

// MARK: - Agent Status

enum VMAgentStatus: String, Codable, Equatable {
    case idle, thinking, writing, searching, reading, working, done, error, waitingApproval
}

struct VMAgentState: Codable, Equatable {
    var status: VMAgentStatus = .idle
    var currentTask: String = ""
    var currentAppID: String?
    var currentFilePath: String?
    var progress: Double = 0
    var lastUpdated: Date = Date()

    mutating func update(status: VMAgentStatus, task: String = "", appID: String? = nil, file: String? = nil, progress: Double = 0) {
        self.status = status; self.currentTask = task; self.currentAppID = appID
        self.currentFilePath = file; self.progress = progress; self.lastUpdated = Date()
    }
}

// MARK: - VM Desktop Configuration

struct VMDesktopConfig: Codable, Equatable {
    var dockPosition: DockPosition = .bottom
    var dockAutoHide: Bool = false
    var showDesktopIcons: Bool = true
    var wallpaperColorHex: String = "#F5F0E8"

    enum DockPosition: String, Codable { case bottom, left }
}

// MARK: - VM Session

struct VMSession: Identifiable, Codable, Equatable {
    let id: UUID
    var openWindows: [VMWindow]
    var clipboard: VMClipboard
    var agentState: VMAgentState
    var desktopConfig: VMDesktopConfig
    var activityLog: [VMActivityEntry]
    var notifications: [VMNotification]
    var createdAt: Date
    var updatedAt: Date

    init(id: UUID = UUID(), openWindows: [VMWindow] = [], clipboard: VMClipboard = VMClipboard(),
         agentState: VMAgentState = VMAgentState(), desktopConfig: VMDesktopConfig = VMDesktopConfig(),
         activityLog: [VMActivityEntry] = [], notifications: [VMNotification] = [],
         createdAt: Date = Date(), updatedAt: Date = Date()) {
        self.id = id; self.openWindows = openWindows; self.clipboard = clipboard
        self.agentState = agentState; self.desktopConfig = desktopConfig
        self.activityLog = activityLog; self.notifications = notifications
        self.createdAt = createdAt; self.updatedAt = updatedAt
    }
}
