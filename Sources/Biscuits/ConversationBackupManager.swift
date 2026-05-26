import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Manages conversation backups. Zips all conversation JSON files into timestamped
/// archives in ~/Library/Application Support/Biscuits/v2/Backups/.
actor ConversationBackupManager {
    private let conversationsDir: URL
    private let backupsDir: URL

    init(
        conversationsDir: URL = BiscuitsStorage.directory(named: "v2/Conversations"),
        backupsDir: URL = BiscuitsStorage.directory(named: "v2/Backups")
    ) {
        self.conversationsDir = conversationsDir
        self.backupsDir = backupsDir
        try? FileManager.default.createDirectory(at: backupsDir, withIntermediateDirectories: true)
    }

    /// Create a backup of all conversations. Returns the backup URL on success.
    @discardableResult
    func backupNow() async throws -> URL {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: conversationsDir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        let jsonFiles = files.filter { $0.pathExtension == "json" }
        guard !jsonFiles.isEmpty else { throw BackupError.noConversations }

        let timestamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let backupName = "backup_\(timestamp)"
        let tempDir = fm.temporaryDirectory.appendingPathComponent(backupName, isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        // Guarantee cleanup on every exit path. The previous code only
        // called `fm.removeItem` after `process.waitUntilExit()`, so any
        // `copyItem` / `process.run()` throw left the temp dir behind.
        // With hundreds of multi-MB conversation JSONs that's a real disk
        // leak; worse, the orphaned tree under `/var/folders/.../T/` has
        // the same plaintext conversation content the user asked to back
        // up and is never reaped until the OS scrubs its temp dir on boot.
        defer { try? fm.removeItem(at: tempDir) }

        // Copy all conversation JSONs to temp dir
        for file in jsonFiles {
            try fm.copyItem(at: file, to: tempDir.appendingPathComponent(file.lastPathComponent))
        }

        // Create ZIP using /usr/bin/ditto (available on all macOS).
        // BUG FIX: previously spawned `Process()` directly + `waitUntilExit()`
        // without draining stdout/stderr — ditto on large archives can write
        // progress diagnostics to stderr and fill the 16-64 KB pipe buffer,
        // hanging the parent on `waitUntilExit()` forever. Route through
        // `ProcessRunner.runCapturing` which drains both pipes concurrently
        // (matches the project-wide ProcessRunner discipline from the project guardrails).
        let zipURL = backupsDir.appendingPathComponent("\(backupName).zip")
        let result: ProcessRunner.Result
        do {
            result = try await ProcessRunner.runCapturing(
                executable: "/usr/bin/ditto",
                arguments: ["-c", "-k", "--sequesterRsrc", tempDir.path, zipURL.path]
            )
        } catch {
            throw BackupError.zipFailed
        }
        guard result.exitCode == 0 else {
            throw BackupError.zipFailed
        }

        BiscuitsLog.storage.info("Conversation backup created: \(zipURL.lastPathComponent) (\(jsonFiles.count) conversations)")
        return zipURL
    }

    /// Maximum age for backup files (30 days). Backups older than this are
    /// pruned regardless of count.
    private static let maxBackupAgeDays: TimeInterval = 30 * 86400

    /// Maximum total size of all backups combined (1 GB). When exceeded, the
    /// oldest backups are pruned until the total is under the cap.
    private static let maxTotalBackupBytes: Int = 1_073_741_824

    /// Remove old backups using multiple criteria:
    /// 1. Keep at most `keepLast` recent backups.
    /// 2. Delete backups older than 30 days.
    /// 3. Delete oldest backups if total size exceeds 1 GB.
    func pruneOldBackups(keepLast: Int = 5) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: backupsDir,
            includingPropertiesForKeys: [.creationDateKey, .fileSizeKey],
            options: .skipsHiddenFiles
        ) else { return }

        let zips = files.filter { $0.pathExtension == "zip" }
            .compactMap { url -> (url: URL, date: Date, size: Int)? in
                let values = try? url.resourceValues(forKeys: [.creationDateKey, .fileSizeKey])
                let date = values?.creationDate ?? .distantPast
                let size = values?.fileSize ?? 0
                return (url, date, size)
            }
            .sorted { $0.date > $1.date } // newest first

        let now = Date()
        var toDelete: Set<URL> = []

        // Rule 1: keep at most `keepLast` recent backups
        for entry in zips.dropFirst(keepLast) {
            toDelete.insert(entry.url)
        }

        // Rule 2: delete backups older than 30 days
        for entry in zips {
            if now.timeIntervalSince(entry.date) > Self.maxBackupAgeDays {
                toDelete.insert(entry.url)
            }
        }

        // Rule 3: enforce total size cap (1 GB)
        // Remove already-scheduled deletions from the running total
        let remaining = zips.filter { !toDelete.contains($0.url) }
        var totalSize = remaining.reduce(0) { $0 + $1.size }
        if totalSize > Self.maxTotalBackupBytes {
            // Delete oldest first until we're under the cap
            for entry in remaining.reversed() {
                if totalSize <= Self.maxTotalBackupBytes { break }
                toDelete.insert(entry.url)
                totalSize -= entry.size
            }
        }

        for url in toDelete {
            try? fm.removeItem(at: url)
        }

        if !toDelete.isEmpty {
            BiscuitsLog.storage.info("Pruned \(toDelete.count) old backup(s)")
        }
    }

    /// Restore conversations from a backup ZIP. Merges by ID — skips if a newer version exists.
    func restoreFromBackup(url: URL) async throws -> Int {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("restore_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        // Unzip via ProcessRunner so stdout/stderr are drained concurrently —
        // ditto on damaged archives can produce verbose stderr that would
        // otherwise fill the pipe buffer and hang `waitUntilExit()` forever.
        let result: ProcessRunner.Result
        do {
            result = try await ProcessRunner.runCapturing(
                executable: "/usr/bin/ditto",
                arguments: ["-x", "-k", url.path, tempDir.path]
            )
        } catch {
            throw BackupError.unzipFailed
        }
        guard result.exitCode == 0 else { throw BackupError.unzipFailed }

        let decoder = BiscuitsStorage.makeDecoder()
        var restoredCount = 0

        // Walk extracted files
        guard let extracted = try? fm.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return 0 }

        // Handle nested directory (ditto may create a subdirectory)
        var jsonFiles: [URL] = []
        for item in extracted {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: item.path, isDirectory: &isDir), isDir.boolValue {
                if let nested = try? fm.contentsOfDirectory(at: item, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) {
                    jsonFiles.append(contentsOf: nested.filter { $0.pathExtension == "json" })
                }
            } else if item.pathExtension == "json" {
                jsonFiles.append(item)
            }
        }

        for file in jsonFiles {
            guard let data = try? Data(contentsOf: file),
                  let conv = try? decoder.decode(Conversation.self, from: data) else { continue }

            let destPath = conversationsDir.appendingPathComponent("\(conv.id.uuidString).json")
            if fm.fileExists(atPath: destPath.path) {
                // Only overwrite if backup is newer
                if let existingData = try? Data(contentsOf: destPath),
                   let existing = try? decoder.decode(Conversation.self, from: existingData),
                   existing.updatedAt >= conv.updatedAt {
                    continue
                }
            }
            // TOCTOU guard (matches fix #113): narrow restored conversation
            // birth mode to 0600. Restore writes a full transcript JSON that
            // mirrors the primary conversation store — same exposure class.
            // umask restore MUST be in a defer — if a future edit adds any
            // throw between the umask narrow and the restore (or if
            // `try? data.write` is upgraded to `try`), the process umask
            // would be permanently narrowed and every subsequent write in
            // this process would birth 0600. Putting it in defer survives
            // those edits.
            // Propagate write failures rather than silently incrementing the
            // restored count. Disk-full / permission-denied previously
            // produced a "restored N" success message while the file was
            // never written.
            do {
                let oldMask = umask(0o077)
                defer { umask(oldMask) }
                do {
                    try data.write(to: destPath, options: .atomic)
                    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destPath.path)
                } catch {
                    BiscuitsLog.storage.warning("Failed to restore conversation \(conv.id.uuidString): \(error.localizedDescription)")
                    continue
                }
            }
            restoredCount += 1
        }

        BiscuitsLog.storage.info("Restored \(restoredCount) conversations from backup")
        return restoredCount
    }

    /// Date of the most recent backup, or nil if no backups exist.
    func lastBackupDate() -> Date? {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: backupsDir, includingPropertiesForKeys: [.creationDateKey], options: .skipsHiddenFiles) else { return nil }
        return files.filter { $0.pathExtension == "zip" }
            .compactMap { try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate }
            .max()
    }

    /// Whether an auto-backup should run (> 24h since last backup).
    func shouldAutoBackup() -> Bool {
        guard let last = lastBackupDate() else { return true }
        return Date().timeIntervalSince(last) > 86400
    }

    /// List all available backup files with their dates and sizes.
    func listBackups() -> [(url: URL, date: Date, sizeBytes: Int)] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: backupsDir, includingPropertiesForKeys: [.creationDateKey, .fileSizeKey], options: .skipsHiddenFiles) else { return [] }
        return files.filter { $0.pathExtension == "zip" }
            .compactMap { url -> (URL, Date, Int)? in
                let values = try? url.resourceValues(forKeys: [.creationDateKey, .fileSizeKey])
                guard let date = values?.creationDate else { return nil }
                return (url, date, values?.fileSize ?? 0)
            }
            .sorted { $0.1 > $1.1 }
    }

    enum BackupError: LocalizedError {
        case noConversations, zipFailed, unzipFailed
        var errorDescription: String? {
            switch self {
            case .noConversations: return "No conversations to back up."
            case .zipFailed: return "Failed to create backup archive."
            case .unzipFailed: return "Failed to extract backup archive."
            }
        }
    }
}
