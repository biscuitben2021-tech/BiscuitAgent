import SwiftUI

/// Multiple instances of the real `GoldenCircleView` that drift lazily across
/// the desktop as a living wallpaper. Fully non-interactive — all hit testing
/// is disabled so clicks pass straight through to windows, dock, and icons.
///
/// Each ball reflects the agent's current animation state (idle, thinking,
/// writing, etc.) using the exact same golden circle animation as everywhere
/// else in the UI — just floating randomly instead of following the cursor.
struct AmbientGoldenWallpaperView: View {
    @EnvironmentObject var vmState: VMState
    @EnvironmentObject var chatVM: ChatViewModel

    let desktopSize: CGSize

    @State private var orbs: [FloatingOrb] = []
    @State private var startTime: Date = Date()

    private let orbCount = 6

    private var ballState: AgentAnimationState {
        switch chatVM.speechService.state {
        case .recording: return .recording
        case .transcribing: return .transcribing
        default: return AgentAnimationState.from(vmState.session.agentState.status)
        }
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
            let t = timeline.date.timeIntervalSince(startTime)
            ZStack {
                ForEach(orbs) { orb in
                    GoldenCircleView(state: ballState, size: orb.size)
                        .frame(width: orb.size, height: orb.size)
                        .opacity(orb.opacity)
                        .position(
                            x: orbX(orb: orb, time: t, width: desktopSize.width),
                            y: orbY(orb: orb, time: t, height: desktopSize.height)
                        )
                }
            }
        }
        .allowsHitTesting(false)
        .onAppear { seedOrbs() }
        .onChange(of: desktopSize) { _ in seedOrbs() }
    }

    // MARK: - Drift math

    /// Slow Lissajous-style horizontal drift.
    private func orbX(orb: FloatingOrb, time: Double, width: CGFloat) -> CGFloat {
        let margin = orb.size
        let range = max(1, width - margin * 2)
        let normalized = (sin(time * orb.driftSpeedX + orb.phase) + 1.0) / 2.0
        return margin + range * normalized
    }

    /// Slow Lissajous-style vertical drift.
    private func orbY(orb: FloatingOrb, time: Double, height: CGFloat) -> CGFloat {
        let margin = orb.size
        let range = max(1, height - margin * 2)
        let normalized = (cos(time * orb.driftSpeedY + orb.phaseY) + 1.0) / 2.0
        return margin + range * normalized
    }

    // MARK: - Seed

    private func seedOrbs() {
        guard desktopSize.width > 0, desktopSize.height > 0 else { return }
        var rng = SystemRandomNumberGenerator()
        orbs = (0..<orbCount).map { _ in
            FloatingOrb(
                size: CGFloat.random(in: 28...56, using: &rng),
                opacity: Double.random(in: 0.15...0.4, using: &rng),
                phase: Double.random(in: 0...(2 * .pi), using: &rng),
                phaseY: Double.random(in: 0...(2 * .pi), using: &rng),
                driftSpeedX: Double.random(in: 0.06...0.18, using: &rng),
                driftSpeedY: Double.random(in: 0.05...0.15, using: &rng)
            )
        }
        startTime = Date()
    }
}

// MARK: - Floating Orb Model

private struct FloatingOrb: Identifiable {
    let id = UUID()
    let size: CGFloat
    let opacity: Double
    let phase: Double
    let phaseY: Double
    let driftSpeedX: Double
    let driftSpeedY: Double
}
