import SwiftUI
#if canImport(AppKit)
import AppKit
#endif

/// Settings section for the post-run training data miner (Task 19).
///
/// Shows the master opt-in toggle, a clear privacy explanation, the current
/// example/disk-usage counters from `TrainingDataMiner`, and Export / Delete-all
/// buttons that drive an NSSavePanel and a destructive confirmation dialog.
///
/// All disk operations route through `TrainingDataMiner` so the view stays a
/// dumb shell — it never touches the JSONL files directly. The miner is held
/// as an `@ObservedObject` so the example count badge updates live as new
/// turns get promoted to disk in the background.
struct TrainingDataView: View {
    @EnvironmentObject var settingsStore: BiscuitsSettingsStore
    @ObservedObject var miner: TrainingDataMiner

    @State private var showDeleteConfirm = false
    @State private var lastActionMessage: String?

    private let accentGold = Color(hex: "#C89B3C")

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Training Data")
                .font(.headline)

            // Privacy-first explanation. Stays visible even when the toggle
            // is off so users can read it before deciding to opt in.
            Text("When on, Biscuits passively saves high-quality finished turns (positive self-critique, no tool errors, no follow-up frustration) as OpenAI fine-tuning JSONL. **Nothing leaves this Mac** — files live in `~/Library/Application Support/Biscuits/v2/TrainingData/` and are only shared when you click Export below.")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Toggle(isOn: $settingsStore.settings.collectTrainingData) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Collect training data")
                        .font(.system(size: 13))
                    Text("Off by default — opt in")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
            }
            .toggleStyle(.switch)
            .tint(accentGold)

            Divider().padding(.vertical, 4)

            // Live counters — examples on disk + total bytes used. Pulled
            // straight from the miner so the view doesn't have to poll.
            statsRow

            HStack(spacing: 8) {
                Button {
                    runExport()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "square.and.arrow.up")
                        Text("Export…")
                    }
                }
                .buttonStyle(.bordered)
                .disabled(miner.collectedExampleCount == 0)

                Button(role: .destructive) {
                    showDeleteConfirm = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "trash")
                        Text("Delete all")
                    }
                }
                .buttonStyle(.bordered)
                .disabled(miner.collectedExampleCount == 0)

                Spacer()

                Button {
                    miner.recountFromDisk()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Re-scan the training data folder")
            }

            if let msg = lastActionMessage {
                Text(msg)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
            if let err = miner.lastError {
                Text(err)
                    .font(.system(size: 11))
                    .foregroundColor(.red)
            }
        }
        .onAppear { miner.recountFromDisk() }
        .alert("Delete all training data?", isPresented: $showDeleteConfirm) {
            Button("Cancel", role: .cancel) {}
            Button("Delete all", role: .destructive) {
                miner.deleteAll()
                lastActionMessage = "Deleted all collected training data."
            }
        } message: {
            Text("This permanently removes every JSONL file in the training data folder. There is no undo.")
        }
    }

    // MARK: - Stats row

    @ViewBuilder
    private var statsRow: some View {
        HStack(spacing: 12) {
            statTile(
                icon: "doc.text.magnifyingglass",
                title: "Examples",
                value: "\(miner.collectedExampleCount)"
            )
            statTile(
                icon: "internaldrive",
                title: "Disk usage",
                value: formatBytes(miner.diskUsageBytes)
            )
        }
    }

    @ViewBuilder
    private func statTile(icon: String, title: String, value: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundColor(accentGold)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                Text(value)
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
            }
            Spacer()
        }
        .padding(8)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.secondary.opacity(0.08))
        )
    }

    // MARK: - Export

    /// Build the merged JSONL bundle and hand it to an NSSavePanel so the user
    /// can drop the dataset wherever they like. The miner returns a temp URL —
    /// we copy it to the chosen destination rather than moving so the temp
    /// stays around for cleanup by the OS.
    private func runExport() {
        #if canImport(AppKit)
        let bundleURL: URL
        do {
            bundleURL = try miner.makeExportArchive()
        } catch {
            lastActionMessage = "Export failed: \(error.localizedDescription)"
            return
        }

        let panel = NSSavePanel()
        panel.title = "Export Biscuits Training Data"
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "biscuits-training.jsonl"
        panel.canCreateDirectories = true

        let response = panel.runModal()
        guard response == .OK, let dest = panel.url else {
            lastActionMessage = "Export cancelled."
            return
        }

        do {
            // Overwrite if the user picked an existing path.
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.copyItem(at: bundleURL, to: dest)
            lastActionMessage = "Exported \(miner.collectedExampleCount) examples to \(dest.lastPathComponent)."
        } catch {
            lastActionMessage = "Export failed: \(error.localizedDescription)"
        }
        #endif
    }

    // MARK: - Helpers

    private func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}
