import SwiftUI

/// Lightweight metadata card for archive files. We deliberately don't try to
/// list contents from inside the app (would require shelling out to unzip /
/// tar / etc and dealing with progress + cancellation). Instead we tell the
/// user what they're looking at and suggest the obvious action.
struct ArchivePreviewPane: View {
    let name: String
    let size: Int64

    private var formattedSize: String {
        let f = ByteCountFormatter()
        f.allowedUnits = [.useKB, .useMB, .useGB]
        f.countStyle = .file
        return f.string(fromByteCount: size)
    }

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "archivebox.fill")
                .font(.system(size: 72))
                .foregroundStyle(
                    LinearGradient(
                        colors: [Color(hex: "#C89B3C"), Color(hex: "#8B6914")],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    )
                )

            VStack(spacing: 4) {
                Text(name)
                    .font(.system(size: 16, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(formattedSize)
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .monospacedDigit()
            }

            Text("Archives are previewed as metadata only.\nAsk the agent to extract this file if you need its contents.")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
