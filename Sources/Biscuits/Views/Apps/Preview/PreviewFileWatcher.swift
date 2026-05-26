import Foundation
import Combine

// MARK: - Preview File Watcher
//
// Lightweight `DispatchSourceFileSystemObject`-based watcher used ONLY by the
// preview pane to know when to reload after the agent edits a file. This is
// distinct from `Agent/Tier4/FileSystemWatcher` (which uses FSEventStream and
// persists watch records for daemon-fired ingestion pipelines) — the preview
// case wants a synchronous, callback-on-the-main-actor, debounced reload of
// ONE file plus its sibling directory, with cheap teardown when the user
// picks a different file.
//
// Why both files + parent dir:
//   * The file's own descriptor catches in-place writes (`echo > foo.html`).
//   * The parent dir's descriptor catches replace-via-rename and atomic-write
//     patterns (`mv foo.html.tmp foo.html`) — the original FD goes stale on
//     the rename so we'd miss the edit if we only watched the file.
//
// Both fire `onChange` on the main actor after a 250ms debounce, which is
// long enough to coalesce a "save + sibling CSS save" save burst and short
// enough to feel live.

@MainActor
final class PreviewFileWatcher {
    private var fileSource: DispatchSourceFileSystemObject?
    private var dirSource: DispatchSourceFileSystemObject?
    private var fileFD: Int32 = -1
    private var dirFD: Int32 = -1
    private var debounceWorkItem: DispatchWorkItem?

    /// Fires on the main actor after a 250ms debounce. Set this before
    /// calling `start(...)`; reassign safely while a watch is active.
    var onChange: (() -> Void)?

    /// Begin watching `url` and its parent directory. Stops any prior watch
    /// first, so the same watcher can be re-pointed when the user picks a
    /// different file. Silently no-ops on URLs that aren't file:// or that
    /// don't exist yet — the agent may write the file moments later, in
    /// which case the parent-dir watcher catches the create event and the
    /// caller can re-arm via `start` once the file appears.
    func start(url: URL) {
        stop()
        guard url.isFileURL else { return }
        let path = url.path
        let dirPath = url.deletingLastPathComponent().path

        // Open the parent directory first — even if the file itself doesn't
        // exist yet, the parent typically does (the agent just hasn't
        // written the leaf yet) and the rename/create event fires there.
        dirFD = Darwin.open(dirPath, O_EVTONLY)
        if dirFD >= 0 {
            let src = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: dirFD,
                eventMask: [.write, .rename, .delete, .extend],
                queue: .main
            )
            src.setEventHandler { [weak self] in
                self?.scheduleFire()
            }
            src.setCancelHandler { [weak self] in
                guard let self else { return }
                if self.dirFD >= 0 {
                    Darwin.close(self.dirFD)
                    self.dirFD = -1
                }
            }
            dirSource = src
            src.resume()
        }

        // Open the file directly. `O_EVTONLY` is the kernel hint that we
        // only want change notifications, not data — the FD does not count
        // toward soft-rlimit_nofile maxfiles. If the file doesn't exist,
        // the dir-source above is enough to notice when it appears.
        fileFD = Darwin.open(path, O_EVTONLY)
        if fileFD >= 0 {
            let src = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fileFD,
                eventMask: [.write, .extend, .delete, .rename],
                queue: .main
            )
            src.setEventHandler { [weak self] in
                self?.scheduleFire()
            }
            src.setCancelHandler { [weak self] in
                guard let self else { return }
                if self.fileFD >= 0 {
                    Darwin.close(self.fileFD)
                    self.fileFD = -1
                }
            }
            fileSource = src
            src.resume()
        }
    }

    /// Tear down both file and directory watches. Safe to call repeatedly.
    func stop() {
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        if let s = fileSource { s.cancel() }
        if let s = dirSource { s.cancel() }
        fileSource = nil
        dirSource = nil
    }

    deinit {
        // Don't touch state from the dispatch sources here — the main-actor
        // teardown is best-effort, and DispatchSource cancel handlers close
        // the FDs themselves. Just nil out the work item.
        debounceWorkItem?.cancel()
    }

    /// Coalesce events: cancel any pending fire and schedule a fresh one
    /// 250ms out. This collapses a save burst (file + sibling CSS + JS all
    /// land within a few ms of each other) into a single reload.
    private func scheduleFire() {
        debounceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.onChange?()
        }
        debounceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(250), execute: work)
    }
}
