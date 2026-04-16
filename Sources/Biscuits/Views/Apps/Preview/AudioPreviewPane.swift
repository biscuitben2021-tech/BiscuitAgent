import SwiftUI
import AVKit

/// Reuses AVKit's `VideoPlayer` for audio — it gives us a transport bar with
/// scrubber and time display for free, which is everything an audio preview
/// needs without writing custom UI.
///
/// Hardened: asset probing matches VideoPreviewPane so corrupt or misnamed
/// audio files show an error card instead of crashing.
struct AudioPreviewPane: View {
    let url: URL

    @State private var player: AVPlayer?
    @State private var loadFailed: Bool = false

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: loadFailed ? "exclamationmark.triangle.fill" : "waveform.circle.fill")
                .font(.system(size: 84))
                .foregroundStyle(
                    LinearGradient(
                        colors: loadFailed
                            ? [Color.orange.opacity(0.8), Color.red.opacity(0.6)]
                            : [Color(hex: "#C89B3C"), Color(hex: "#8B6914")],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    )
                )
                .padding(.top, 32)

            Text(url.lastPathComponent)
                .font(.system(size: 14, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 24)

            if loadFailed {
                Text("Could not open audio file")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else if let player {
                VideoPlayer(player: player)
                    .frame(height: 60)
                    .padding(.horizontal, 24)
                    .onAppear { player.play() }
                    .onDisappear { player.pause() }
            } else {
                ProgressView().padding()
            }

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: url) {
            await loadPlayer()
        }
    }

    private func loadPlayer() async {
        player = nil
        loadFailed = false
        let asset = AVURLAsset(url: url)
        let playable: Bool = await {
            do {
                return try await asset.load(.isPlayable)
            } catch {
                return false
            }
        }()
        guard playable else {
            loadFailed = true
            return
        }
        player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
    }
}
