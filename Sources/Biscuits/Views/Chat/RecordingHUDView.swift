import SwiftUI

/// Floating HUD that pops onto the chat view whenever speech-to-text is doing
/// anything the user should know about — preparing the model, recording, or
/// transcribing. Designed to be very visible so the user never wonders whether
/// speech-to-text is active.
struct RecordingHUDView: View {
    @ObservedObject var speech: SpeechToTextService
    let onStop: () -> Void

    // BUG FIX (the project guardrails anti-pattern #3): the original implementation
    // drove a `pulse` scale via `withAnimation(.repeatForever)` started in
    // `.onAppear` with no matching teardown. `.repeatForever` is sticky in
    // SwiftUI — it leaks across view-identity reuse and keeps the main
    // thread busy long after the HUD logically goes away. The HUD's
    // pulsing was decorative, not informational, so the scale animation is
    // removed entirely.
    @State private var startedAt: Date = Date()
    @State private var now: Date = Date()
    @State private var lastKind: HUDKind? = nil

    private let timer = Timer.publish(every: 0.1, on: .main, in: .common).autoconnect()

    var body: some View {
        Group {
            if let kind = activeKind {
                hud(kind: kind)
                    .transition(.move(edge: .top).combined(with: .opacity))
            } else {
                EmptyView()
            }
        }
        .animation(.spring(response: 0.38, dampingFraction: 0.8), value: activeKind)
        .onChange(of: activeKind) { newKind in
            // Reset the elapsed timer whenever the HUD transitions to a new
            // active state (e.g. loading → recording).
            if newKind != lastKind {
                startedAt = Date()
                lastKind = newKind
            }
        }
    }

    // MARK: - HUD body

    @ViewBuilder
    private func hud(kind: HUDKind) -> some View {
        HStack(spacing: 12) {
            indicator(for: kind)
                .frame(width: 36, height: 22)

            VStack(alignment: .leading, spacing: 1) {
                Text(kind.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.primary)
                Text(kind.subtitle(elapsed: elapsed, state: speech.state))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Button(action: onStop) {
                ZStack {
                    Circle()
                        .fill(kind.stopButtonColor)
                        .frame(width: 26, height: 26)
                    Image(systemName: kind == .error ? "xmark" : "stop.fill")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.white)
                }
            }
            .buttonStyle(.plain)
            .disabled(!kind.stopButtonEnabled)
            .help(kind.stopHelp)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule()
                .stroke(kind.strokeColor, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
        .onAppear {
            startedAt = Date()
            lastKind = kind
        }
        .onReceive(timer) { date in
            now = date
        }
    }

    @ViewBuilder
    private func indicator(for kind: HUDKind) -> some View {
        switch kind {
        case .loading:
            LoadingDots()
        case .recording:
            WaveformBars(active: true)
        case .transcribing:
            GoldenCircleView(state: .transcribing, size: 22)
                .frame(width: 22, height: 22)
        case .error:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 16, weight: .bold))
                .foregroundColor(.red)
        }
    }

    // MARK: - State helpers

    private var elapsed: TimeInterval {
        max(0, now.timeIntervalSince(startedAt))
    }

    private var activeKind: HUDKind? {
        switch speech.state {
        case .loading: return .loading
        case .recording: return .recording
        case .transcribing: return .transcribing
        case .error: return .error
        default: return nil
        }
    }

    private enum HUDKind: Equatable {
        case loading
        case recording
        case transcribing
        case error

        var title: String {
            switch self {
            case .loading: return "Preparing speech model…"
            case .recording: return "Recording…"
            case .transcribing: return "Transcribing…"
            case .error: return "Speech unavailable"
            }
        }

        func subtitle(elapsed: TimeInterval, state: SpeechState) -> String {
            switch self {
            case .loading:
                if case .loading(let progress) = state, let progress {
                    let pct = Int((progress * 100).rounded())
                    return "Downloading Whisper model — \(pct)%"
                }
                return "First run only. Tap × to cancel."
            case .recording:
                let seconds = Int(elapsed)
                let m = seconds / 60
                let s = seconds % 60
                return String(format: "%d:%02d  •  Speaks 普通话 or English — tap stop to transcribe", m, s)
            case .transcribing:
                return "WhisperKit is converting your speech"
            case .error:
                if case .error(let msg) = state {
                    return msg
                }
                return "Unknown error"
            }
        }

        var stopButtonColor: Color {
            switch self {
            case .recording: return .red
            case .error: return .red.opacity(0.85)
            default: return .secondary.opacity(0.45)
            }
        }

        var strokeColor: Color {
            switch self {
            case .recording: return Color.red.opacity(0.35)
            case .error: return Color.red.opacity(0.45)
            default: return DesignSystem.accent.opacity(0.35)
            }
        }

        var stopButtonEnabled: Bool {
            switch self {
            case .recording, .loading, .error: return true
            case .transcribing: return false
            }
        }

        var stopHelp: String {
            switch self {
            case .recording: return "Stop recording"
            case .loading: return "Cancel model download"
            case .transcribing: return "Transcribing…"
            case .error: return "Dismiss"
            }
        }
    }
}

// MARK: - Waveform bars
//
// BUG FIX (the project guardrails anti-pattern #3): the previous implementation drove a
// `TimelineView(.animation(minimumInterval: 1/30))` + `Canvas` per HUD
// mount. This HUD coexists with the entire chat LazyVStack — running a
// 30 FPS draw loop alongside an in-flight assistant stream is the exact
// load profile anti-pattern #3 forbids. The bars are now five static
// SwiftUI primitives with fixed amplitudes; the HUD's title/subtitle text
// already tells the user that recording is active.

private struct WaveformBars: View {
    let active: Bool

    // Fixed amplitude profile that visually reads as a waveform without
    // the cost of a continuous animation loop. Five bars ascending then
    // descending so the centre stays prominent.
    private static let amplitudes: [CGFloat] = [0.45, 0.85, 0.65, 0.95, 0.55]

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let barWidth = size.width / CGFloat(WaveformBars.amplitudes.count * 2 - 1)
            HStack(alignment: .center, spacing: barWidth) {
                ForEach(Array(WaveformBars.amplitudes.enumerated()), id: \.offset) { _, amp in
                    let amplitude = active ? amp : 0.2
                    Capsule()
                        .fill(Color.red.opacity(0.85))
                        .frame(width: barWidth, height: size.height * amplitude)
                }
            }
            .frame(width: size.width, height: size.height)
        }
    }
}

// MARK: - Loading dots
//
// BUG FIX (the project guardrails anti-pattern #3): previously a 30 FPS Canvas with a
// `sin`-driven pulse per dot. Replaced by a single SwiftUI `ProgressView`
// (the platform spinner has lifecycle-correct semantics and is the
// canonical "we're working" affordance). Three primitives, no Canvas.

private struct LoadingDots: View {
    var body: some View {
        // `ProgressView()` with a small control size + accent tint reads
        // as a tight indeterminate spinner and stops automatically when
        // the view disappears — no leaked `.repeatForever` animations.
        ProgressView()
            .controlSize(.small)
            .progressViewStyle(.circular)
            .tint(DesignSystem.accent)
    }
}

// MARK: - Preview

#if DEBUG
struct RecordingHUDView_Previews: PreviewProvider {
    static var previews: some View {
        let svc = SpeechToTextService()
        return VStack(spacing: 24) {
            RecordingHUDView(speech: svc) {}
            Button("Toggle state") {
                // for visual debugging only
            }
        }
        .padding(40)
        .frame(width: 420, height: 200)
        .background(Color.gray.opacity(0.1))
    }
}
#endif
