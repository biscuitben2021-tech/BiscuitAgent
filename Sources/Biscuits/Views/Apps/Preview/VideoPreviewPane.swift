import SwiftUI
import AVKit

/// AVKit-based video player. AVPlayer streams from disk so we don't load
/// the whole movie into memory.
///
/// Hardened: we probe the asset with `AVAsset.load(.isPlayable)` before
/// creating the player. Previously, feeding AVPlayer a file that claimed to
/// be .mp4 but wasn't actually a valid media container would crash on
/// playback attempt — there was no async validation step and failures
/// surfaced as dyld-level crashes.
struct VideoPreviewPane: View {
    let url: URL

    @State private var player: AVPlayer?
    @State private var loadFailed: Bool = false

    var body: some View {
        Group {
            if loadFailed {
                errorState
            } else if let player {
                VideoPlayer(player: player)
                    .onAppear { player.play() }
                    .onDisappear { player.pause() }
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color.black)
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
        let item = AVPlayerItem(asset: asset)
        player = AVPlayer(playerItem: item)
    }

    private var errorState: some View {
        VStack(spacing: 10) {
            Image(systemName: "play.slash")
                .font(.system(size: 36))
                .foregroundColor(.secondary.opacity(0.5))
            Text("Could not play video")
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(.white)
            Text(url.lastPathComponent)
                .font(.caption)
                .foregroundColor(.white.opacity(0.7))
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
