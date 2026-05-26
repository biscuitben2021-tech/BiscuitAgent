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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // BUG FIX (anti-pattern #3 + open issue #2): suspend the wallpaper's
    // animation pipeline when the app moves to the background. There's no
    // user-visible reason to burn CPU/GPU drawing 6 orbs into an occluded
    // window, and the wallpaper was previously a third concurrent timer
    // alongside AgentActivityPanel + VoiceControlHUDView even when the
    // user wasn't looking at Biscuits.
    @Environment(\.scenePhase) private var scenePhase

    let desktopSize: CGSize

    @State private var orbs: [FloatingOrb] = []
    @State private var startTime: Date = Date()

    private let orbCount = 6

    /// 30 Hz was overkill for slow Lissajous drift; the visible motion is
    /// indistinguishable from 15 Hz and the halved tick rate cuts main-
    /// thread work in half. Reduce Motion still bypasses the timer entirely.
    private static let timelineInterval: Double = 1.0 / 15.0

    private var ballState: AgentAnimationState {
        switch chatVM.speechService.state {
        case .recording: return .recording
        case .transcribing: return .transcribing
        default: return AgentAnimationState.from(vmState.session.agentState.status)
        }
    }

    /// Pause the wallpaper animation when the agent is mid-turn (its UI
    /// pipeline is contending with TextKit and Combine churn already) OR
    /// when the window is not in the foreground. Reduce Motion is the
    /// orthogonal "user opted out" signal handled below.
    private var shouldAnimate: Bool {
        guard scenePhase == .active else { return false }
        return vmState.session.agentState.status == .idle
    }

    var body: some View {
        Group {
            if reduceMotion || !shouldAnimate {
                orbLayer(time: 0)
            } else {
                TimelineView(.animation(minimumInterval: Self.timelineInterval)) { timeline in
                    orbLayer(time: timeline.date.timeIntervalSince(startTime))
                }
            }
        }
        .allowsHitTesting(false)
        .onAppear { seedOrbs() }
        .onChange(of: desktopSize) { _ in seedOrbs() }
    }

    private func orbLayer(time: Double) -> some View {
        ZStack {
            ForEach(orbs) { orb in
                // BUG FIX (anti-pattern #3): each orb's inner GoldenCircleView
                // would otherwise mount its own 60Hz TimelineView+Canvas.
                // With 6 orbs that's 6 concurrent 60Hz draw loops layered
                // under the wallpaper's own 30Hz outer TimelineView — a main-
                // thread saturator on top of the chat pipeline. The orbs
                // already drift via the outer time parameter; their inner
                // state animation is decorative-only here, so we pause it.
                GoldenCircleView(state: ballState, size: orb.size, paused: true)
                    .frame(width: orb.size, height: orb.size)
                    .opacity(orb.opacity)
                    .position(
                        x: orbX(orb: orb, time: time, width: desktopSize.width),
                        y: orbY(orb: orb, time: time, height: desktopSize.height)
                    )
            }
        }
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
